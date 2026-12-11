// E21 S15 part 3a (G93): loopback probe analysis (n60/measure.h v13) at the eight standard rates. Known delays, gains,
// steps and clock drift are built into synthetic captures and must be read back; the probe stimulus is deterministic.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static std::vector<float> stimulus(double rate, double seconds, uint64_t seed = N60_MEASURE_LOOPBACK_DEFAULT_SEED) {
    std::vector<float> x(n60_measure_loopback_stimulus_frames(rate, seconds));
    if (n60_measure_loopback_stimulus(rate, seed, x.data(), x.size()) != N60_MEASURE_OK) x.clear();
    return x;
}

static std::vector<float> delayed(const std::vector<float> &x, size_t d, float gain = 1.0f, size_t tail = 2000) {
    std::vector<float> y(d + x.size() + tail, 0.0f);
    for (size_t i = 0; i < x.size(); ++i) y[d + i] = gain * x[i];
    return y;
}

static n60_measure_loopback_report analyse(const std::vector<float> &ref, const std::vector<float> &cap, double rate,
                                           int32_t fitGain = 0) {
    n60_measure_loopback_report r{};
    const int32_t status = n60_measure_loopback_analyse(ref.empty() ? nullptr : ref.data(), ref.size(), cap.data(),
                                                        cap.size(), rate, N60_MEASURE_LOOPBACK_DEFAULT_SEARCH_SECONDS,
                                                        fitGain, &r);
    CHECK(status == N60_MEASURE_OK, "analyse status %d", status);
    return r;
}

static void stimulusIsDeterministicAndBounded() {
    CHECK(n60_measure_loopback_stimulus_frames(48000, 0.2) == 9600, "frames");
    CHECK(n60_measure_loopback_stimulus_frames(44100, 1e-5) == 0, "0.441 frames rounds to 0");
    CHECK(n60_measure_loopback_stimulus_frames(44100, -1) == 0, "negative");
    CHECK(n60_measure_loopback_stimulus_frames(NAN, 1) == 0, "nan");
    CHECK(n60_measure_loopback_stimulus_frames(1e300, 1e300) == 0, "huge rate refused, no overflow");
    CHECK(n60_measure_loopback_stimulus_frames(48000, 1e9) == 0, "huge length refused");
    float one = 1;
    CHECK(n60_measure_loopback_stimulus(1e300, 1, &one, 1) == N60_MEASURE_ERR_ARGUMENT, "huge rate stimulus");
    CHECK(n60_measure_loopback_stimulus(48000, 1, nullptr, 4) == N60_MEASURE_ERR_ARGUMENT, "null out");
    CHECK(n60_measure_loopback_stimulus(0, 1, nullptr, 0) == N60_MEASURE_OK, "empty is fine");
    for (double rate : kRates) {
        const auto a = stimulus(rate, 0.2);
        const auto b = stimulus(rate, 0.2);
        const auto c = stimulus(rate, 0.2, 7);
        CHECK(a.size() == static_cast<size_t>(std::lround(rate * 0.2)) && a == b, "rate %g: deterministic", rate);
        CHECK(a != c, "rate %g: seed changes the stream", rate);
        CHECK(a.front() == 0.0f && a.back() == 0.0f, "rate %g: faded ends", rate);
        const double peak = n60_measure_loopback_sample_peak_dbfs(a.data(), a.size());
        CHECK(peak <= -11.99 && peak > -12.5, "rate %g: peak %g dBFS", rate, peak);
        // Uncorrelated across seeds.
        double ab = 0, aa = 0, cc = 0;
        for (size_t i = 0; i < a.size(); ++i) { ab += double(a[i]) * c[i]; aa += double(a[i]) * a[i]; cc += double(c[i]) * c[i]; }
        CHECK(std::fabs(ab / std::sqrt(aa * cc)) < 0.05, "rate %g: seeds correlate %g", rate, ab / std::sqrt(aa * cc));
    }
}

static void delayRecoveredAtEightRates() {
    for (double rate : kRates) {
        const auto ref = stimulus(rate, 1);
        const size_t d = static_cast<size_t>(rate * 0.0037);
        const auto r = analyse(ref, delayed(ref, d), rate);
        CHECK(r.hasLatency == 1, "rate %g: latency found", rate);
        CHECK(std::fabs(r.delaySamples - double(d)) < 0.05, "rate %g: delay %g vs %zu", rate, r.delaySamples, d);
        CHECK(std::fabs(r.latencyMs - double(d) / rate * 1000.0) < 0.05 / rate * 1000.0, "rate %g: ms", rate);
        CHECK(r.correlation > 0.999, "rate %g: correlation %g", rate, r.correlation);
        CHECK(r.hasNullDepth == 1 && r.nullDepthDb < -120, "rate %g: null %g", rate, r.nullDepthDb);
        CHECK(r.stepCount == 0 && r.hasFirstStep == 0, "rate %g: %llu steps", rate, (unsigned long long)r.stepCount);
        CHECK(r.frames == ref.size() + d + 2000 && r.sampleRate == rate, "rate %g: frames", rate);
        // A half-level capture: the delay holds; the null fails unless the gain is fitted.
        const auto half = delayed(ref, d, 0.5f);
        const auto plain = analyse(ref, half, rate);
        const auto fitted = analyse(ref, half, rate, 1);
        CHECK(plain.hasLatency == 1 && std::fabs(plain.delaySamples - double(d)) < 0.05, "rate %g: half delay", rate);
        CHECK(std::fabs(plain.nullDepthDb - 20 * std::log10(0.5)) < 0.01, "rate %g: unfitted null %g", rate, plain.nullDepthDb);
        CHECK(fitted.nullDepthDb < -100, "rate %g: fitted null %g", rate, fitted.nullDepthDb);
        // Direct search with an explicit lag window, as the shell's CoreSpectrumPortTests do.
        n60_measure_loopback_delay e{};
        const auto cap = delayed(ref, d);
        CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 4096, cap.data(), cap.size(), 0, d + 500, rate, &e) == 1,
              "rate %g: find", rate);
        CHECK(std::fabs(e.samples - double(d)) < 0.25 && std::fabs(e.seconds - e.samples / rate) < 1e-15, "rate %g: %g", rate, e.samples);
        // A window that excludes the true lag finds no strong peak.
        CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 4096, cap.data(), cap.size(), d + 100, d + 600, rate, &e) == 0,
              "rate %g: no peak outside the window", rate);
    }
}

static void delayRefusals() {
    const auto ref = stimulus(48000, 0.5);
    const auto cap = delayed(ref, 100);
    n60_measure_loopback_delay e{};
    CHECK(n60_measure_loopback_find_delay(nullptr, 0, 0, 16, cap.data(), cap.size(), 0, 10, 48000, &e) == 0, "null ref");
    CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 8, cap.data(), cap.size(), 0, 10, 48000, &e) == 0, "short segment");
    CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), ref.size(), 4096, cap.data(), cap.size(), 0, 10, 48000, &e) == 0, "start");
    CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 4096, cap.data(), cap.size(), 10, 5, 48000, &e) == 0, "lags");
    CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 4096, cap.data(), 1000, 0, 10, 48000, &e) == 0, "short capture");
    CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 4096, cap.data(), cap.size(), 0, 10, 0, &e) == 0, "rate");
    {
        // A lag window whose correlation would exceed the transform limit is refused (offline, about 68 MB).
        std::vector<float> wide(static_cast<size_t>(N60_MEASURE_MAX_TRANSFORM) + 65536u, 0.0f);
        for (size_t i = 0; i < ref.size(); ++i) wide[i + 100] = ref[i];  // the reference, 100 samples late
        CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 4096, wide.data(), wide.size(), 0,
                                              N60_MEASURE_MAX_TRANSFORM, 48000, &e) == 0, "transform limit");
        // Just inside the limit the same signal is found.
        CHECK(n60_measure_loopback_find_delay(ref.data(), ref.size(), 0, 4096, wide.data(), wide.size(), 0,
                                              N60_MEASURE_MAX_TRANSFORM - 2 * 4096, 48000, &e) == 1 &&
                  std::fabs(e.samples - 100) < 0.01,
              "inside limit");
    }
    std::vector<float> silent(ref.size(), 0.0f);
    CHECK(n60_measure_loopback_find_delay(silent.data(), silent.size(), 0, 4096, cap.data(), cap.size(), 0, 200, 48000, &e) == 0, "silent");
    // Unrelated noise: no delay, so nothing delay-based is reported.
    const auto other = stimulus(48000, 1, 99);
    const auto r = analyse(stimulus(48000, 1), other, 48000);
    CHECK(r.hasLatency == 0 && r.hasNullDepth == 0 && r.hasDrift == 0 && r.stepCount == 0, "uncorrelated");
    // Levels only (no reference).
    const auto levels = analyse({}, cap, 48000);
    CHECK(levels.hasLatency == 0 && levels.samplePeakDbfs > -12.5 && levels.truePeakDbfs >= levels.samplePeakDbfs, "levels only");
    n60_measure_loopback_report rep{};
    CHECK(n60_measure_loopback_analyse(ref.data(), ref.size(), cap.data(), cap.size(), 48000, 0.25, 0, nullptr) == N60_MEASURE_ERR_ARGUMENT, "null report");
    CHECK(n60_measure_loopback_analyse(ref.data(), ref.size(), cap.data(), cap.size(), -1, 0.25, 0, &rep) == N60_MEASURE_ERR_ARGUMENT, "bad rate");
    CHECK(n60_measure_loopback_analyse(ref.data(), ref.size(), cap.data(), cap.size(), 1e300, 0.25, 0, &rep) == N60_MEASURE_ERR_ARGUMENT, "huge rate");
    CHECK(n60_measure_loopback_analyse(ref.data(), ref.size(), cap.data(), cap.size(), 48000, 1e300, 0, &rep) == N60_MEASURE_ERR_ARGUMENT, "huge search");
    double ppm = 0;
    CHECK(n60_measure_loopback_drift_ppm(ref.data(), ref.size(), cap.data(), cap.size(), 48000, 1024, 1e300, &ppm) == 0, "huge drift search");
    uint64_t ev = 0;
    CHECK(n60_measure_loopback_step_events(ref.data(), ref.size(), cap.data(), cap.size(), 100, NAN, &ev, 1) == 0, "nan threshold");
}

static void samplePeakAndTruePeak() {
    CHECK(n60_measure_loopback_sample_peak_dbfs(nullptr, 0) == N60_MEASURE_LOOPBACK_DB_FLOOR, "empty");
    const float three[] = {0.25f, -0.5f, 0.1f};
    CHECK(std::fabs(n60_measure_loopback_sample_peak_dbfs(three, 3) - 20 * std::log10(0.5)) < 1e-9, "three");
    CHECK(n60_measure_loopback_true_peak_dbfs(three, 3) == n60_measure_loopback_sample_peak_dbfs(three, 3), "short: sample peak");
    for (double rate : kRates) {
        // fs/4 at 45 degrees: every sample at 0.7071, true peak 1.0, at any rate.
        std::vector<float> x(2000);
        for (size_t i = 0; i < x.size(); ++i) x[i] = float(std::sin(kPi / 2 * double(i) + kPi / 4));
        const double sp = n60_measure_loopback_sample_peak_dbfs(x.data(), x.size());
        const double tp = n60_measure_loopback_true_peak_dbfs(x.data(), x.size());
        CHECK(std::fabs(sp + 3.0103) < 0.02 && std::fabs(tp) < 0.1 && tp >= sp, "rate %g: sp %g tp %g", rate, sp, tp);
        // A 997 Hz tone at 0.5: true peak within 0.05 dB of -6.02 and never below the sample peak.
        std::vector<float> s(size_t(rate / 10));
        for (size_t i = 0; i < s.size(); ++i) s[i] = float(0.5 * std::sin(2 * kPi * 997 * double(i) / rate));
        const double tps = n60_measure_loopback_true_peak_dbfs(s.data(), s.size());
        CHECK(std::fabs(tps - 20 * std::log10(0.5)) < 0.05, "rate %g: 997 Hz true peak %g", rate, tps);
    }
}

static void nullDepth() {
    const auto ref = stimulus(48000, 1);
    double depth = 0;
    CHECK(n60_measure_loopback_null_depth_db(ref.data(), ref.size(), ref.data(), ref.size(), 0, 0, &depth) == 1 &&
          depth == N60_MEASURE_LOOPBACK_DB_FLOOR, "identical %g", depth);
    auto changed = ref;
    changed[20000] += 0.01f;
    CHECK(n60_measure_loopback_null_depth_db(ref.data(), ref.size(), changed.data(), changed.size(), 0, 0, &depth) == 1 &&
          depth > -120 && depth < -40, "changed %g", depth);
    CHECK(n60_measure_loopback_null_depth_db(ref.data(), ref.size(), ref.data(), ref.size(), ref.size(), 0, &depth) == 0, "delay past end");
    std::vector<float> silent(100, 0.0f);
    CHECK(n60_measure_loopback_null_depth_db(silent.data(), silent.size(), ref.data(), ref.size(), 0, 0, &depth) == 0, "silent ref");
}

static void stepsAboveThresholdOnly() {
    for (double rate : kRates) {
        const size_t n = size_t(rate / 2);
        std::vector<float> tone(n);
        for (size_t i = 0; i < n; ++i) tone[i] = float(0.25 * std::sin(2 * kPi * 1000 * double(i) / rate));
        const size_t d = 100;
        auto captured = delayed(tone, d);
        for (size_t i = d + n / 2; i < captured.size(); ++i) captured[i] += 0.01f;  // -40 dBFS DC step
        uint64_t events[4] = {0, 0, 0, 0};
        const uint64_t count = n60_measure_loopback_step_events(tone.data(), n, captured.data(), captured.size(), d, -60, events, 4);
        CHECK(count == 1, "rate %g: %llu events", rate, (unsigned long long)count);
        CHECK(count >= 1 && (events[0] + 2 >= n / 2 && events[0] <= n / 2 + 2), "rate %g: at %llu", rate, (unsigned long long)events[0]);
        CHECK(n60_measure_loopback_step_events(tone.data(), n, captured.data(), captured.size(), d, -60, nullptr, 0) == 1,
              "rate %g: count without storage", rate);
        auto small = delayed(tone, d);
        for (size_t i = d + n / 2; i < small.size(); ++i) small[i] += 0.0002f;  // -74 dBFS
        CHECK(n60_measure_loopback_step_events(tone.data(), n, small.data(), small.size(), d, -60, events, 4) == 0, "rate %g: small", rate);
        // Two separated clicks count twice; the report keeps the first time.
        auto clicks = delayed(tone, d);
        clicks[d + n / 4] += 0.05f;
        clicks[d + 3 * n / 4] += 0.05f;
        CHECK(n60_measure_loopback_step_events(tone.data(), n, clicks.data(), clicks.size(), d, -60, events, 1) == 2 &&
              events[0] + 1 >= n / 4 && events[0] <= n / 4 + 1, "rate %g: two clicks, first kept", rate);
    }
}

static void driftAtEightRates() {
    for (double rate : kRates) {
        const auto ref = stimulus(rate, 4);
        const double drift = 100e-6, d = 50.0;
        // The capture clock runs slow: sample j shows the reference at (j - d)(1 - drift).
        std::vector<float> captured(ref.size() + 200, 0.0f);
        for (size_t j = 0; j < captured.size(); ++j) {
            const double p = (double(j) - d) * (1 - drift);
            if (p < 0 || p >= double(ref.size() - 1)) continue;
            const size_t i = size_t(p);
            const float f = float(p - double(i));
            captured[j] = ref[i] * (1 - f) + ref[i + 1] * f;
        }
        double ppm = 0;
        CHECK(n60_measure_loopback_drift_ppm(ref.data(), ref.size(), captured.data(), captured.size(), rate,
                                             N60_MEASURE_LOOPBACK_DEFAULT_WINDOW, 0.25, &ppm) == 1 &&
              std::fabs(ppm - 100) < 5, "rate %g: drift %g ppm", rate, ppm);
        const auto still = delayed(ref, 50);
        CHECK(n60_measure_loopback_drift_ppm(ref.data(), ref.size(), still.data(), still.size(), rate,
                                             N60_MEASURE_LOOPBACK_DEFAULT_WINDOW, 0.25, &ppm) == 1 && std::fabs(ppm) < 1,
              "rate %g: no drift %g", rate, ppm);
        const auto r = analyse(ref, captured, rate);
        CHECK(r.hasDrift == 1 && std::fabs(r.driftPpm - 100) < 5, "rate %g: report drift %g", rate, r.driftPpm);
    }
    const auto shortRef = stimulus(48000, 0.5);
    double ppm = 0;
    CHECK(n60_measure_loopback_drift_ppm(shortRef.data(), 1000, shortRef.data(), shortRef.size(), 48000, 8192, 0.25, &ppm) == 0,
          "short run refused");
}

int main() {
    stimulusIsDeterministicAndBounded();
    delayRecoveredAtEightRates();
    delayRefusals();
    samplePeakAndTruePeak();
    nullDepth();
    stepsAboveThresholdOnly();
    driftAtEightRates();
    if (failures == 0) std::printf("measure loopback ok\n");
    return failures ? 1 : 0;
}
