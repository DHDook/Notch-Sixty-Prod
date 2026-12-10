// E21 S14 part 2 (G6, G78): n60_measure_power_spectrum, the spectrum plan and n60_measure_convolve against direct
// DFT and direct convolution references, at the eight standard rates (a windowed tone's peak bin and level).
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <utility>
#include <vector>

#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...)                                  \
    do {                                                  \
        if (!(cond)) {                                    \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);            \
            std::fprintf(stderr, "\n");                   \
            ++failures;                                   \
        }                                                 \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static std::vector<float> noise(uint64_t n, uint32_t seed) {
    std::vector<float> x(n);
    for (auto &v : x) {
        seed = seed * 1664525u + 1013904223u;
        v = static_cast<float>(seed >> 8) / 8388608.0f - 1.0f;
    }
    return x;
}

static void testPowerMatchesDirectDFT() {
    const uint64_t size = 64;
    const auto x = noise(40, 7);  // shorter than size: zero padded
    std::vector<double> power(size / 2 + 1);
    CHECK(n60_measure_power_spectrum(x.data(), x.size(), size, power.data(), power.size()) == N60_MEASURE_OK, "power");
    double worst = 0;
    for (uint64_t k = 0; k <= size / 2; ++k) {
        double re = 0, im = 0;
        for (uint64_t j = 0; j < x.size(); ++j) {
            const double a = -2 * kPi * double(j * k) / double(size);
            re += x[j] * std::cos(a);
            im += x[j] * std::sin(a);
        }
        worst = std::fmax(worst, std::fabs(power[k] - (re * re + im * im)) / (re * re + im * im + 1e-12));
    }
    CHECK(worst < 1e-9, "power vs direct DFT relative error %.3e", worst);

    n60_measure_spectrum_plan *plan = nullptr;
    CHECK(n60_measure_spectrum_plan_create(size, &plan) == N60_MEASURE_OK && plan != nullptr, "plan");
    CHECK(n60_measure_spectrum_plan_size(plan) == size, "plan size");
    std::vector<float> padded(size, 0.0f);
    for (size_t i = 0; i < x.size(); ++i) padded[i] = x[i];
    std::vector<double> viaPlan(size / 2 + 1);
    CHECK(n60_measure_spectrum_plan_power(plan, padded.data(), viaPlan.data()) == N60_MEASURE_OK, "plan power");
    for (uint64_t k = 0; k <= size / 2; ++k) CHECK(viaPlan[k] == power[k], "plan bin %llu differs", (unsigned long long)k);
    n60_measure_spectrum_plan_destroy(plan);
}

static void testArguments() {
    std::vector<double> p(9);
    const float x[4] = {1, 0, 0, 0};
    CHECK(n60_measure_power_spectrum(x, 4, 12, p.data(), p.size()) == N60_MEASURE_ERR_ARGUMENT, "non power of two");
    CHECK(n60_measure_power_spectrum(x, 4, 2, p.data(), p.size()) == N60_MEASURE_ERR_ARGUMENT, "too small");
    CHECK(n60_measure_power_spectrum(x, 4, 32, p.data(), p.size()) == N60_MEASURE_ERR_CAPACITY, "capacity");
    CHECK(n60_measure_power_spectrum(x, 4, uint64_t(N60_MEASURE_MAX_TRANSFORM) * 2, p.data(), ~0ull) == N60_MEASURE_ERR_SIZE,
          "too large");
    n60_measure_spectrum_plan *plan = reinterpret_cast<n60_measure_spectrum_plan *>(1);
    CHECK(n60_measure_spectrum_plan_create(3, &plan) == N60_MEASURE_ERR_ARGUMENT && plan == nullptr, "plan size");
    CHECK(n60_measure_spectrum_plan_power(nullptr, x, p.data()) == N60_MEASURE_ERR_ARGUMENT, "null plan");
    n60_measure_spectrum_plan_destroy(nullptr);
    float out[8];
    uint64_t n = 0;
    CHECK(n60_measure_convolve(x, 4, x, 4, out, 6, &n) == N60_MEASURE_ERR_CAPACITY, "conv capacity");
    CHECK(n60_measure_convolve(x, 0, x, 4, out, 8, &n) == N60_MEASURE_ERR_ARGUMENT, "conv empty");
}

static void testConvolveMatchesDirect() {
    const uint64_t lengths[][2] = {{1, 1}, {5, 300}, {32, 33}, {33, 32}, {200, 1000}, {4096, 4096}};
    for (const auto &len : lengths) {
        const auto a = noise(len[0], 3);
        const auto b = noise(len[1], 11);
        const uint64_t count = len[0] + len[1] - 1;
        std::vector<float> out(count + 3, 99.0f);
        uint64_t produced = 0;
        CHECK(n60_measure_convolve(a.data(), a.size(), b.data(), b.size(), out.data(), out.size(), &produced) ==
                  N60_MEASURE_OK && produced == count,
              "convolve %llu x %llu", (unsigned long long)len[0], (unsigned long long)len[1]);
        double worst = 0, peak = 0;
        for (uint64_t n = 0; n < count; ++n) {
            double ref = 0;
            for (uint64_t i = 0; i < len[0]; ++i) {
                if (n >= i && n - i < len[1]) ref += double(a[i]) * double(b[n - i]);
            }
            peak = std::fmax(peak, std::fabs(ref));
            worst = std::fmax(worst, std::fabs(ref - out[n]));
        }
        CHECK(worst <= 1e-6 * std::fmax(peak, 1.0), "convolve %llu x %llu error %.3e (peak %.3f)",
              (unsigned long long)len[0], (unsigned long long)len[1], worst, peak);
        CHECK(out[count] == 99.0f, "wrote past the result");
    }
}

// A Hann-windowed 1 kHz tone at each rate: the peak bin is the tone's bin, and sum(window)^2 / 4 recovers the
// amplitude squared (the scaling the spectrogram and meters rely on).
static void testToneAtEveryRate() {
    for (double rate : kRates) {
        const uint64_t size = rate > 200000 ? 32768 : 8192;
        const double hz = 1000.0;
        const uint64_t bin = static_cast<uint64_t>(std::lround(hz * size / rate));
        const double toneHz = bin * rate / size;  // on a bin centre
        std::vector<float> x(size);
        double windowSum = 0;
        for (uint64_t i = 0; i < size; ++i) {
            const double w = 0.5 - 0.5 * std::cos(2 * kPi * double(i) / double(size));
            windowSum += w;
            x[i] = static_cast<float>(w * 0.5 * std::sin(2 * kPi * toneHz * double(i) / rate));
        }
        n60_measure_spectrum_plan *plan = nullptr;
        CHECK(n60_measure_spectrum_plan_create(size, &plan) == N60_MEASURE_OK, "plan at %.0f", rate);
        std::vector<double> power(size / 2 + 1);
        CHECK(n60_measure_spectrum_plan_power(plan, x.data(), power.data()) == N60_MEASURE_OK, "power at %.0f", rate);
        uint64_t best = 0;
        for (uint64_t k = 1; k <= size / 2; ++k) {
            if (power[k] > power[best]) best = k;
        }
        CHECK(best == bin, "%.0f Hz: peak bin %llu want %llu", rate, (unsigned long long)best, (unsigned long long)bin);
        const double amplitude = 2.0 * std::sqrt(power[bin]) / windowSum;
        CHECK(std::fabs(20 * std::log10(amplitude / 0.5)) < 0.01, "%.0f Hz: tone level %.4f", rate, amplitude);
        n60_measure_spectrum_plan_destroy(plan);
    }
}

// E21 S14 part 3 (realtime review note 6 of #932): worker-thread cost of the double-precision spectrum plan at 384 kHz.
// The busiest analysis load there is the 10 s spectrogram (480 columns, hop 8,000 samples: 48 columns a second at 32,768
// points) plus the RTA on every 50 ms worker tick (a 32,768-point low band and an 8,192-point high band, 20 times a
// second). These constants mirror Swift: SpectrogramRing.columns (480) and SpectrogramWindow.tenSeconds in
// NotchSixty/Diagnostics/SpectrogramBitActivity.swift, AnalysisRTA.lowSize (32,768) and the sampleRate / 50 high size in
// AnalysisMeters.swift, and the 50 ms timer of the workers in ProductionAnalysisWorker.swift; update them together.
// Each plan call is timed as the median of several runs. An optimised build must stay under a quarter of one core; a
// Debug build (shared CI runners, no optimisation; about 6% on an M4) only under one full core. The workers run at user-initiated
// QoS, never on the time-constraint render threads, so this bounds analysis CPU, not render latency.
static double medianPlanSeconds(uint64_t size, int runs) {
    n60_measure_spectrum_plan *plan = nullptr;
    if (n60_measure_spectrum_plan_create(size, &plan) != N60_MEASURE_OK) return 1.0;
    const auto x = noise(size, 11);
    std::vector<double> power(size / 2 + 1);
    std::vector<double> times;
    n60_measure_spectrum_plan_power(plan, x.data(), power.data());  // warm caches
    for (int r = 0; r < runs; ++r) {
        const auto t0 = std::chrono::steady_clock::now();
        n60_measure_spectrum_plan_power(plan, x.data(), power.data());
        times.push_back(std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count());
    }
    n60_measure_spectrum_plan_destroy(plan);
    for (size_t i = 1; i < times.size(); ++i) {
        for (size_t j = i; j > 0 && times[j] < times[j - 1]; --j) std::swap(times[j], times[j - 1]);
    }
    return times[times.size() / 2];
}

static void testWorkerCostAt384k() {
    const double spectrogramColumnsPerSecond = 480.0 / 10.0;  // SpectrogramRing.columns over the 10 s window
    const double rtaPerSecond = 1.0 / 0.05;  // one RTA band set per 50 ms worker tick
    const double t32k = medianPlanSeconds(32768, 15);
    const double t8k = medianPlanSeconds(8192, 15);
    const double perSecond = spectrogramColumnsPerSecond * t32k + rtaPerSecond * (t32k + t8k);
    std::printf("spectrum plan at 384 kHz: 32768 points %.1f us, 8192 points %.1f us, analysis load %.2f%% of one core\n",
                t32k * 1e6, t8k * 1e6, perSecond * 100.0);
#ifdef NDEBUG
    const double limit = 0.25;
#else
    const double limit = 1.0;
#endif
    CHECK(perSecond < limit, "spectrum plan analysis load %.3f s per second at 384 kHz (limit %.2f)", perSecond, limit);
}

// E21 S14 part 5 (G90): the complex DFT plan against a direct DFT, the inverse round trip, and a tone's bin at the
// FFT size a 100 ms analysis needs at each of the eight standard rates.
static void testDftPlanMatchesDirect() {
    const uint64_t n = 32;
    n60_measure_dft_plan *plan = nullptr;
    CHECK(n60_measure_dft_plan_create(n, &plan) == N60_MEASURE_OK && plan != nullptr, "dft create");
    CHECK(n60_measure_dft_plan_size(plan) == n, "dft size");
    const auto re = noise(n, 3), im = noise(n, 5);
    for (int inverse = 0; inverse < 2; ++inverse) {
        std::vector<float> outRe(n), outIm(n);
        CHECK(n60_measure_dft_plan_execute(plan, inverse, re.data(), im.data(), outRe.data(), outIm.data()) == N60_MEASURE_OK, "dft run");
        const double sign = inverse ? 1.0 : -1.0;
        double worst = 0;
        for (uint64_t k = 0; k < n; ++k) {
            double sr = 0, si = 0;
            for (uint64_t j = 0; j < n; ++j) {
                const double a = sign * 2.0 * kPi * static_cast<double>(j * k) / static_cast<double>(n);
                sr += re[j] * std::cos(a) - im[j] * std::sin(a);
                si += re[j] * std::sin(a) + im[j] * std::cos(a);
            }
            worst = std::fmax(worst, std::fmax(std::fabs(sr - outRe[k]), std::fabs(si - outIm[k])));
        }
        CHECK(worst < 1e-4, "dft vs direct (inverse %d) worst %g", inverse, worst);
    }
    // In place and round trip: inverse(forward(x)) / n == x.
    std::vector<float> a = re, b = im;
    CHECK(n60_measure_dft_plan_execute(plan, 0, a.data(), b.data(), a.data(), b.data()) == N60_MEASURE_OK, "in place");
    CHECK(n60_measure_dft_plan_execute(plan, 1, a.data(), b.data(), a.data(), b.data()) == N60_MEASURE_OK, "in place inverse");
    for (uint64_t i = 0; i < n; ++i) {
        CHECK(std::fabs(a[i] / static_cast<float>(n) - re[i]) < 1e-5 && std::fabs(b[i] / static_cast<float>(n) - im[i]) < 1e-5, "round trip %llu", static_cast<unsigned long long>(i));
    }
    CHECK(n60_measure_dft_plan_execute(nullptr, 0, a.data(), b.data(), a.data(), b.data()) == N60_MEASURE_ERR_ARGUMENT, "null plan");
    n60_measure_dft_plan_destroy(plan);
    n60_measure_dft_plan *bad = nullptr;
    CHECK(n60_measure_dft_plan_create(24, &bad) == N60_MEASURE_ERR_ARGUMENT && bad == nullptr, "non power of two");
    CHECK(n60_measure_dft_plan_create(1, &bad) == N60_MEASURE_ERR_ARGUMENT, "size 1");
    CHECK(n60_measure_dft_plan_create(N60_MEASURE_MAX_TRANSFORM * 2ull, &bad) == N60_MEASURE_ERR_SIZE, "too large");
    CHECK(n60_measure_dft_plan_create(8, nullptr) == N60_MEASURE_ERR_ARGUMENT, "null out");
}

static void testDftToneAtEveryRate() {
    for (double rate : kRates) {
        uint64_t n = 1;
        while (static_cast<double>(n) < 0.1 * rate) n <<= 1;
        n60_measure_dft_plan *plan = nullptr;
        CHECK(n60_measure_dft_plan_create(n, &plan) == N60_MEASURE_OK, "create at %.0f", rate);
        const uint64_t bin = n / 8;
        std::vector<float> re(n), im(n, 0.0f), outRe(n), outIm(n);
        for (uint64_t i = 0; i < n; ++i) re[i] = static_cast<float>(std::cos(2.0 * kPi * static_cast<double>(bin * i % n) / static_cast<double>(n)));
        CHECK(n60_measure_dft_plan_execute(plan, 0, re.data(), im.data(), outRe.data(), outIm.data()) == N60_MEASURE_OK, "run at %.0f", rate);
        uint64_t peak = 0;
        double best = 0;
        for (uint64_t k = 0; k < n; ++k) {
            const double m = std::hypot(outRe[k], outIm[k]);
            if (m > best) { best = m; peak = k; }
        }
        CHECK(peak == bin || peak == n - bin, "tone bin at %.0f: %llu", rate, static_cast<unsigned long long>(peak));
        CHECK(std::fabs(best - static_cast<double>(n) / 2.0) < 1e-3 * static_cast<double>(n), "tone level at %.0f: %g", rate, best);
        n60_measure_dft_plan_destroy(plan);
    }
}

int main() {
    CHECK(n60_measure_abi_version() == N60_MEASURE_ABI_VERSION, "abi");
    testPowerMatchesDirectDFT();
    testArguments();
    testConvolveMatchesDirect();
    testToneAtEveryRate();
    testWorkerCostAt384k();
    testDftPlanMatchesDirect();
    testDftToneAtEveryRate();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("measure spectrum: ok\n");
    return 0;
}
