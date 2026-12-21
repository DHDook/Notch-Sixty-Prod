// E38 I16 S37: dual-channel FFT estimator (measure v30) at the eight standard rates. A synthetic room (a delay, three
// reflections and a peaking biquad, all in discrete time so the true response is known exactly) is driven by band-limited
// pink noise; the estimator must recover its response, mark sparse programme material low-confidence, correct clock
// drift, and give the room-noise verdicts. Plus the resampler and the mono mix.
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
using Cx = std::complex<double>;

static uint64_t rngState = 0x1234567ull;
static double uniform() {  // SplitMix64, seeded per test
    rngState += 0x9E3779B97F4A7C15ull;
    uint64_t z = rngState;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    z ^= z >> 31;
    return static_cast<double>(z >> 11) / 9007199254740992.0;
}
static double gauss() { return std::sqrt(-2.0 * std::log(uniform() + 1e-300)) * std::cos(2.0 * kPi * uniform()); }

static void fftInPlace(std::vector<Cx> &a, bool inverse) {
    const size_t n = a.size();
    for (size_t i = 1, j = 0; i < n; ++i) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) std::swap(a[i], a[j]);
    }
    for (size_t len = 2; len <= n; len <<= 1) {
        const Cx wl = std::polar(1.0, (inverse ? 2.0 : -2.0) * kPi / static_cast<double>(len));
        for (size_t i = 0; i < n; i += len) {
            Cx w(1.0, 0.0);
            for (size_t k = 0; k < len / 2; ++k) {
                const Cx u = a[i + k], v = a[i + k + len / 2] * w;
                a[i + k] = u + v;
                a[i + k + len / 2] = u - v;
                w *= wl;
                if ((k & 1023) == 1023) w = std::polar(1.0, (inverse ? 2.0 : -2.0) * kPi * static_cast<double>(k + 1) / static_cast<double>(len));
            }
        }
    }
}

// Periodic noise with spectral amplitude shape(f) and random phases: one period of at least 2 s (a power of two), tiled.
template <class Shape>
static std::vector<float> shapedNoise(double fs, double seconds, Shape shape) {
    size_t period = 1024;
    while (static_cast<double>(period) < 2.0 * fs) period <<= 1;
    std::vector<Cx> spec(period, Cx(0.0, 0.0));
    for (size_t k = 1; k < period / 2; ++k) {
        const double a = shape(static_cast<double>(k) * fs / static_cast<double>(period));
        spec[k] = std::polar(a, 2.0 * kPi * uniform());
        spec[period - k] = std::conj(spec[k]);
    }
    fftInPlace(spec, true);
    const uint64_t n = static_cast<uint64_t>(seconds * fs);
    std::vector<float> x(n);
    for (uint64_t i = 0; i < n; ++i) x[i] = static_cast<float>(spec[i % period].real());
    return x;
}

struct Room {
    int64_t delay;                       // samples
    int64_t refl[3];
    double refG[3];
    double b0, b1, b2, a1, a2;           // peaking biquad
};

static Room makeRoom(double fs) {
    Room r{};
    r.delay = static_cast<int64_t>(0.0047 * fs);
    const double t[3] = {0.0061, 0.0113, 0.0240};
    r.refG[0] = 0.25; r.refG[1] = -0.15; r.refG[2] = 0.1;
    for (int i = 0; i < 3; ++i) r.refl[i] = static_cast<int64_t>(t[i] * fs);
    const double f0 = 400.0, q = 2.0, gdb = 6.0;
    const double A = std::pow(10.0, gdb / 40.0), w0 = 2.0 * kPi * f0 / fs, al = std::sin(w0) / (2.0 * q);
    const double a0 = 1.0 + al / A;
    r.b0 = (1.0 + al * A) / a0; r.b1 = -2.0 * std::cos(w0) / a0; r.b2 = (1.0 - al * A) / a0;
    r.a1 = -2.0 * std::cos(w0) / a0; r.a2 = (1.0 - al / A) / a0;
    return r;
}

static Cx roomResponse(const Room &r, double fs, double f) {
    const double w = 2.0 * kPi * f / fs;
    const Cx z1 = std::polar(1.0, -w), z2 = std::polar(1.0, -2.0 * w);
    Cx h = (r.b0 + r.b1 * z1 + r.b2 * z2) / (1.0 + r.a1 * z1 + r.a2 * z2);
    Cx taps = std::polar(1.0, -w * static_cast<double>(r.delay));
    for (int i = 0; i < 3; ++i) taps += r.refG[i] * std::polar(1.0, -w * static_cast<double>(r.delay + r.refl[i]));
    return h * taps;
}

// capture = preroll silence + take; y is the room output of x delayed so the take starts at `preroll`.
static std::vector<float> runRoom(const Room &r, const std::vector<float> &x, uint64_t preroll, uint64_t tail, double noiseRms) {
    const uint64_t total = preroll + x.size() + tail;
    std::vector<double> y(x.size() + tail, 0.0);
    auto add = [&](int64_t d, double g) {
        for (uint64_t i = 0; i < x.size(); ++i) if (i + d < y.size()) y[i + d] += g * x[i];
    };
    add(r.delay, 1.0);
    for (int i = 0; i < 3; ++i) add(r.delay + r.refl[i], r.refG[i]);
    double z1 = 0, z2 = 0;
    std::vector<float> cap(total, 0.0f);
    for (size_t i = 0; i < y.size(); ++i) {  // transposed direct form II
        const double in = y[i];
        const double out = r.b0 * in + z1;
        z1 = r.b1 * in - r.a1 * out + z2;
        z2 = r.b2 * in - r.a2 * out;
        cap[preroll + i] = static_cast<float>(out);
    }
    if (noiseRms > 0) for (auto &v : cap) v += static_cast<float>(noiseRms * gauss());
    return cap;
}

static double rmsOf(const std::vector<float> &x) {
    double s = 0; for (float v : x) s += static_cast<double>(v) * v; return std::sqrt(s / static_cast<double>(x.size()));
}
static void scaleTo(std::vector<float> &x, double rms) { const double g = rms / rmsOf(x); for (auto &v : x) v = static_cast<float>(v * g); }

static std::vector<float> pink(double fs, double seconds) {
    return shapedNoise(fs, seconds, [](double f) { return 1.0 / std::sqrt(f) / std::sqrt(1.0 + std::pow(10.0 / f, 4.0)) / (1.0 + std::pow(f / 20000.0, 8.0)); });
}

static void testRoom(double fs) {
    rngState = 0x1234567ull + static_cast<uint64_t>(fs);
    const Room room = makeRoom(fs);
    std::vector<float> x = pink(fs, 10.0);
    scaleTo(x, 0.1);
    const uint64_t preroll = static_cast<uint64_t>(3.0 * fs);
    std::vector<float> cap = runRoom(room, x, preroll, static_cast<uint64_t>(0.5 * fs), 1e-5);
    n60_measure_dualfft_params p;
    n60_measure_dualfft_defaults(fs, &p);
    n60_measure_dualfft_result *res = nullptr;
    int32_t st = n60_measure_dualfft_analyse(&p, x.data(), x.size(), cap.data(), cap.size(), preroll, -1.0, &res);
    CHECK(st == N60_MEASURE_OK && res != nullptr, "%.0f analyse status %d", fs, st);
    if (res == nullptr) return;
    n60_measure_dualfft_info info;
    n60_measure_dualfft_info_get(res, &info);
    const double expectDelay = static_cast<double>(room.delay);
    CHECK(std::fabs(info.delay_samples - expectDelay) < 1.0, "%.0f delay %.2f expected %.0f", fs, info.delay_samples, expectDelay);
    CHECK(info.verdict == 0, "%.0f verdict %u", fs, info.verdict);
    CHECK(info.drift_corrected == 0, "%.0f drift corrected without drift (%.2f ppm)", fs, info.drift_ppm);
    std::vector<double> f(info.bins), mag(info.bins), ph(info.bins), coh(info.bins);
    std::vector<uint8_t> conf(info.bins);
    CHECK(n60_measure_dualfft_response(res, f.data(), mag.data(), ph.data(), coh.data(), conf.data(), info.bins) == 0, "response");
    double worstDb = 0, worstDeg = 0, worstF = 0, worstTruth = 0, worstCoh = 0;
    const double hiLimit = 0.9 * 20000.0;
    for (uint32_t k = 1; k < info.bins; ++k) {
        if (f[k] < 30.0 || f[k] > hiLimit) continue;
        // The estimator removed `removed` samples of delay, so the true response gets that delay back out.
        const Cx truth = roomResponse(room, fs, f[k]) * std::polar(1.0, 2.0 * kPi * f[k] / fs * static_cast<double>(info.removed_samples));
        const double dDb = mag[k] - 20.0 * std::log10(std::abs(truth));
        double dPh = (ph[k] - std::arg(truth)) * 180.0 / kPi;
        dPh = std::remainder(dPh, 360.0);
        if (std::fabs(dDb) > worstDb) { worstF = f[k]; worstTruth = 20.0 * std::log10(std::abs(truth)); worstCoh = coh[k]; }
        worstDb = std::max(worstDb, std::fabs(dDb));
        worstDeg = std::max(worstDeg, std::fabs(dPh));
    }
    CHECK(worstDb <= 0.5, "%.0f magnitude error %.3f dB at %.1f Hz (truth %.1f dB, coh %.3f)", fs, worstDb, worstF, worstTruth, worstCoh);
    CHECK(worstDeg <= 5.0, "%.0f phase error %.3f deg", fs, worstDeg);
    CHECK(n60_measure_dualfft_coverage(res, 40.0, 16000.0) > 0.98, "%.0f coverage %.3f", fs, n60_measure_dualfft_coverage(res, 40.0, 16000.0));

    // The impulse response peak sits at the lead (about 1 ms after the removed delay), and the run is repeatable.
    std::vector<float> ir(info.frame_size);
    CHECK(n60_measure_dualfft_ir(res, ir.data(), ir.size()) == 0, "ir");
    size_t peak = 0;
    for (size_t i = 0; i < ir.size(); ++i) if (std::fabs(ir[i]) > std::fabs(ir[peak])) peak = i;
    CHECK(std::llabs(static_cast<int64_t>(peak) + info.removed_samples - room.delay) <= 4 + static_cast<int64_t>(0.0001 * fs),
          "%.0f ir peak %zu removed %lld delay %lld", fs, peak, static_cast<long long>(info.removed_samples), static_cast<long long>(room.delay));
    n60_measure_dualfft_result *res2 = nullptr;
    CHECK(n60_measure_dualfft_analyse(&p, x.data(), x.size(), cap.data(), cap.size(), preroll, -1.0, &res2) == 0, "rerun");
    if (res2 != nullptr) {
        std::vector<float> ir2(info.frame_size);
        n60_measure_dualfft_ir(res2, ir2.data(), ir2.size());
        CHECK(std::memcmp(ir.data(), ir2.data(), ir.size() * sizeof(float)) == 0, "%.0f two runs differ", fs);
        n60_measure_dualfft_destroy(res2);
    }
    // A known delay from a loopback gives the same answer.
    n60_measure_dualfft_result *res3 = nullptr;
    CHECK(n60_measure_dualfft_analyse(&p, x.data(), x.size(), cap.data(), cap.size(), preroll, expectDelay, &res3) == 0, "known");
    if (res3 != nullptr) {
        n60_measure_dualfft_info i3;
        n60_measure_dualfft_info_get(res3, &i3);
        CHECK(std::fabs(i3.delay_samples - expectDelay) < 1.0, "known delay %.2f", i3.delay_samples);
        n60_measure_dualfft_destroy(res3);
    }
    n60_measure_dualfft_destroy(res);
}


// The ESS deconvolution of the same room, smoothed to 1/6 octave, agrees with the pink-noise H1 within 0.5 dB.
static double bandDb(const std::vector<double> &mag, double binHz, double fc) {
    const double w = std::pow(2.0, 1.0 / 12.0);
    const size_t lo = std::max<size_t>(1, static_cast<size_t>(std::ceil(fc / w / binHz)));
    const size_t hi = std::min(mag.size() - 1, static_cast<size_t>(std::floor(fc * w / binHz)));
    double sum = 0.0;
    for (size_t k = lo; k <= hi; ++k) sum += mag[k] * mag[k];
    return 10.0 * std::log10(sum / static_cast<double>(hi - lo + 1));
}

static void testEssAgreement(double fs) {
    rngState = 0xE55 + static_cast<uint64_t>(fs);
    const Room room = makeRoom(fs);
    n60_measure_ess_params ep{};
    ep.sample_rate = fs; ep.start_hz = 20; ep.end_hz = std::min(20000.0, 0.45 * fs);
    ep.duration_seconds = 6.0; ep.level_dbfs = -12; ep.fade_seconds = 0.02; ep.synchronised = 1;
    n60_measure_ess_info ei{};
    CHECK(n60_measure_ess_describe(&ep, &ei) == 0, "describe");
    std::vector<float> sweep(ei.frame_count);
    CHECK(n60_measure_ess_generate(&ep, sweep.data(), sweep.size(), &ei) == 0, "ess");
    std::vector<float> cap = runRoom(room, sweep, 0, static_cast<uint64_t>(0.6 * fs), 0.0);
    uint64_t need = 0;
    std::vector<float> ir(1u << 23);
    CHECK(n60_measure_deconvolve(sweep.data(), sweep.size(), cap.data(), cap.size(), 1e-9, ir.data(), ir.size(), &need) == 0, "deconv");
    std::vector<Cx> spec(need);
    for (uint64_t i = 0; i < need; ++i) spec[i] = Cx(ir[i], 0.0);
    fftInPlace(spec, false);
    std::vector<double> essMag(need / 2 + 1);
    for (size_t k = 0; k < essMag.size(); ++k) essMag[k] = std::abs(spec[k]);

    std::vector<float> x = pink(fs, 10.0);
    scaleTo(x, 0.1);
    const uint64_t preroll = static_cast<uint64_t>(3.0 * fs);
    std::vector<float> cap2 = runRoom(room, x, preroll, static_cast<uint64_t>(0.5 * fs), 1e-5);
    n60_measure_dualfft_params p;
    n60_measure_dualfft_defaults(fs, &p);
    n60_measure_dualfft_result *res = nullptr;
    CHECK(n60_measure_dualfft_analyse(&p, x.data(), x.size(), cap2.data(), cap2.size(), preroll, -1.0, &res) == 0, "pink");
    if (res == nullptr) return;
    n60_measure_dualfft_info info;
    n60_measure_dualfft_info_get(res, &info);
    std::vector<double> mag(info.bins), lin(info.bins);
    n60_measure_dualfft_response(res, nullptr, mag.data(), nullptr, nullptr, nullptr, info.bins);
    for (size_t k = 0; k < lin.size(); ++k) lin[k] = std::pow(10.0, mag[k] / 20.0);
    double worst = 0.0;
    for (double fc = 100.0; fc <= 0.8 * 20000.0; fc *= std::pow(2.0, 1.0 / 6.0)) {
        const double a = bandDb(essMag, fs / static_cast<double>(need), fc);
        const double b = bandDb(lin, fs / info.frame_size, fc);
        worst = std::max(worst, std::fabs(a - b));
    }
    CHECK(worst <= 0.5, "%.0f ESS vs noise H1 differ by %.3f dB at 1/6 octave", fs, worst);
    n60_measure_dualfft_destroy(res);
}

static void testSparseMusic(double fs) {
    rngState = 0xBEEF + static_cast<uint64_t>(fs);
    const Room room = makeRoom(fs);
    // No energy above 6 kHz and none at 200..300 Hz (steep shaping on a dense tone grid).
    std::vector<float> x = shapedNoise(fs, 10.0, [](double f) {
        if (f > 6000.0 || (f > 200.0 && f < 300.0)) return 0.0;
        return 1.0 / std::sqrt(f) / std::sqrt(1.0 + std::pow(10.0 / f, 4.0));
    });
    scaleTo(x, 0.1);
    const uint64_t preroll = static_cast<uint64_t>(3.0 * fs);
    std::vector<float> cap = runRoom(room, x, preroll, static_cast<uint64_t>(0.5 * fs), 1e-5);
    n60_measure_dualfft_params p;
    n60_measure_dualfft_defaults(fs, &p);
    n60_measure_dualfft_result *res = nullptr;
    int32_t st = n60_measure_dualfft_analyse(&p, x.data(), x.size(), cap.data(), cap.size(), preroll, -1.0, &res);
    CHECK(st == N60_MEASURE_OK && res != nullptr, "%.0f sparse status %d", fs, st);
    if (res == nullptr) return;
    n60_measure_dualfft_info info;
    n60_measure_dualfft_info_get(res, &info);
    std::vector<double> f(info.bins);
    std::vector<uint8_t> conf(info.bins);
    n60_measure_dualfft_response(res, f.data(), nullptr, nullptr, nullptr, conf.data(), info.bins);
    int badGap = 0, badHigh = 0, badBody = 0;
    for (uint32_t k = 1; k < info.bins; ++k) {
        if (f[k] >= 232.0 && f[k] <= 265.0 && conf[k]) ++badGap;
        if (f[k] >= 6600.0 && conf[k]) ++badHigh;
        if (((f[k] >= 60.0 && f[k] <= 180.0) || (f[k] >= 350.0 && f[k] <= 5000.0)) && !conf[k]) ++badBody;
    }
    CHECK(badGap == 0, "%.0f confident bins in the gap: %d", fs, badGap);
    CHECK(badHigh == 0, "%.0f confident bins above 6.6 kHz: %d", fs, badHigh);
    CHECK(badBody == 0, "%.0f low-confidence bins in the programme band: %d", fs, badBody);
    CHECK(info.range_count >= 2 && info.range_count <= N60_DUALFFT_MAX_RANGES, "%.0f ranges %u", fs, info.range_count);
    CHECK(n60_measure_dualfft_coverage(res, 400.0, 5000.0) > 0.99, "coverage body");
    CHECK(n60_measure_dualfft_coverage(res, 8000.0, 16000.0) < 0.01, "coverage high");
    n60_measure_dualfft_destroy(res);
}

static void testDrift(double fs, double ppm) {
    rngState = 0xD21F + static_cast<uint64_t>(fs);
    const Room room = makeRoom(fs);
    std::vector<float> x = pink(fs, 14.0);
    scaleTo(x, 0.1);
    const uint64_t preroll = static_cast<uint64_t>(3.0 * fs);
    std::vector<float> cap = runRoom(room, x, preroll, static_cast<uint64_t>(0.5 * fs), 1e-5);
    // The microphone clock runs fast or slow: resample the whole capture with the core's own resampler.
    const double outRate = fs * (1.0 + ppm * 1e-6);
    std::vector<float> slow(n60_measure_resample_count(cap.size(), fs, outRate));
    uint64_t n = 0;
    CHECK(n60_measure_resample(cap.data(), cap.size(), fs, outRate, slow.data(), slow.size(), &n) == 0, "resample");
    // Read back at the nominal rate: the capture is stretched by 1 / (1 + ppm).
    n60_measure_dualfft_params p;
    n60_measure_dualfft_defaults(fs, &p);
    n60_measure_dualfft_result *res = nullptr;
    int32_t st = n60_measure_dualfft_analyse(&p, x.data(), x.size(), slow.data(), n, preroll, -1.0, &res);
    CHECK(st == N60_MEASURE_OK && res != nullptr, "%.0f drift status %d", fs, st);
    if (res == nullptr) return;
    n60_measure_dualfft_info info;
    n60_measure_dualfft_info_get(res, &info);
    CHECK(info.drift_corrected == 1, "%.0f drift %.2f ppm not corrected", fs, info.drift_ppm);
    CHECK(std::fabs(info.drift_ppm - ppm) < 0.1, "%.0f drift %.2f vs %.0f", fs, info.drift_ppm, ppm);
    std::vector<double> f(info.bins), coh(info.bins);
    n60_measure_dualfft_response(res, f.data(), nullptr, nullptr, coh.data(), nullptr, info.bins);
    double minCoh = 1.0;
    for (uint32_t k = 1; k < info.bins; ++k) if (f[k] >= 9000.0 && f[k] <= 11000.0) minCoh = std::min(minCoh, coh[k]);
    CHECK(minCoh >= 0.95, "%.0f coherence at 10 kHz %.3f after drift %.0f ppm", fs, minCoh, ppm);
    n60_measure_dualfft_destroy(res);
}

static void testNoise(double fs) {
    rngState = 0x501E + static_cast<uint64_t>(fs);
    const Room room = makeRoom(fs);
    std::vector<float> x = pink(fs, 12.0);
    scaleTo(x, 0.1);
    const uint64_t preroll = static_cast<uint64_t>(3.0 * fs);
    n60_measure_dualfft_params p;
    n60_measure_dualfft_defaults(fs, &p);
    {   // room noise as loud as the signal: too noisy
        std::vector<float> cap = runRoom(room, x, preroll, static_cast<uint64_t>(0.5 * fs), 0.3 * std::sqrt(fs / 44100.0));
        n60_measure_dualfft_result *res = nullptr;
        // The delay comes from the loopback reference here: correlation cannot find it under this much noise.
        int32_t st = n60_measure_dualfft_analyse(&p, x.data(), x.size(), cap.data(), cap.size(), preroll,
                                                 static_cast<double>(room.delay), &res);
        CHECK(st == N60_MEASURE_ERR_TOO_NOISY && res != nullptr, "%.0f too noisy status %d", fs, st);
        if (res != nullptr) {
            n60_measure_dualfft_info info;
            n60_measure_dualfft_info_get(res, &info);
            CHECK((info.verdict & N60_DUALFFT_VERDICT_TOO_NOISY) != 0, "verdict %u", info.verdict);
            n60_measure_dualfft_destroy(res);
        }
    }
    {   // a 3 s noise burst in the middle of the take, quiet room otherwise
        std::vector<float> cap = runRoom(room, x, preroll, static_cast<uint64_t>(0.5 * fs), 1e-5);
        const uint64_t b0 = preroll + static_cast<uint64_t>(5.0 * fs), b1 = b0 + static_cast<uint64_t>(3.0 * fs);
        for (uint64_t i = b0; i < b1; ++i) cap[i] += static_cast<float>(0.1 * std::sqrt(fs / 44100.0) * gauss());
        n60_measure_dualfft_result *res = nullptr;
        int32_t st = n60_measure_dualfft_analyse(&p, x.data(), x.size(), cap.data(), cap.size(), preroll, -1.0, &res);
        CHECK(st == N60_MEASURE_OK && res != nullptr, "%.0f burst status %d", fs, st);
        if (res != nullptr) {
            n60_measure_dualfft_info info;
            n60_measure_dualfft_info_get(res, &info);
            CHECK((info.verdict & N60_DUALFFT_VERDICT_NOISE_DURING) != 0 && (info.verdict & N60_DUALFFT_VERDICT_TOO_NOISY) == 0,
                  "%.0f burst verdict %u", fs, info.verdict);
            CHECK(info.burst_bands > 10, "%.0f burst bands %u", fs, info.burst_bands);
            n60_measure_dualfft_destroy(res);
        }
    }
}

static double goertzelAmp(const float *x, size_t n, double fs, double f) {
    double re = 0, im = 0;
    for (size_t i = 0; i < n; ++i) {
        const double w = 0.5 * (1.0 - std::cos(2.0 * kPi * static_cast<double>(i) / static_cast<double>(n)));
        const double a = 2.0 * kPi * f * static_cast<double>(i) / fs;
        re += w * x[i] * std::cos(a);
        im -= w * x[i] * std::sin(a);
    }
    return 2.0 * std::sqrt(re * re + im * im) / (0.5 * static_cast<double>(n));
}

static std::vector<float> tone(double fs, double f, size_t n) {
    std::vector<float> x(n);
    for (size_t i = 0; i < n; ++i) x[i] = static_cast<float>(0.5 * std::sin(2.0 * kPi * f * static_cast<double>(i) / fs));
    return x;
}

static void testResampler(double inRate, double outRate) {
    const double lower = std::min(inRate, outRate);
    const size_t inN = static_cast<size_t>(inRate * 0.4);
    // Passband: 0.01 dB flat up to 0.45 of the lower rate.
    double worstRipple = 0;
    for (double frac : {0.02, 0.1, 0.25, 0.4, 0.449}) {
        const double f = frac * lower;
        std::vector<float> x = tone(inRate, f, inN);
        std::vector<float> y(n60_measure_resample_count(inN, inRate, outRate));
        uint64_t n = 0;
        CHECK(n60_measure_resample(x.data(), x.size(), inRate, outRate, y.data(), y.size(), &n) == 0 && n == y.size(), "resample %g -> %g", inRate, outRate);
        const size_t skip = static_cast<size_t>(0.1 * outRate), len = y.size() - 2 * skip;
        const double amp = goertzelAmp(y.data() + skip, len, outRate, f);
        worstRipple = std::max(worstRipple, std::fabs(20.0 * std::log10(amp / 0.5)));
    }
    CHECK(worstRipple <= 0.01, "%g -> %g passband ripple %.4f dB", inRate, outRate, worstRipple);
    // Stopband: a tone at 0.52 of the lower rate (alias or image) is down at least 100 dB.
    if (inRate > outRate) {
        const double fIn = 0.53 * lower;                   // above the output Nyquist, aliases to lower - fIn
        std::vector<float> x = tone(inRate, fIn, inN);
        std::vector<float> y(n60_measure_resample_count(inN, inRate, outRate));
        uint64_t n = 0;
        n60_measure_resample(x.data(), x.size(), inRate, outRate, y.data(), y.size(), &n);
        const size_t skip = static_cast<size_t>(0.1 * outRate), len = y.size() - 2 * skip;
        const double alias = lower - fIn;
        const double amp = goertzelAmp(y.data() + skip, len, outRate, alias);
        const double db = 20.0 * std::log10(std::max(amp, 1e-30) / 0.5);
        CHECK(db <= -100.0, "%g -> %g stopband %.1f dB", inRate, outRate, db);
    } else {
        const double fIn = 0.4 * lower;                    // its image sits at lower - fIn in the output
        std::vector<float> x = tone(inRate, fIn, inN);
        std::vector<float> y(n60_measure_resample_count(inN, inRate, outRate));
        uint64_t n = 0;
        n60_measure_resample(x.data(), x.size(), inRate, outRate, y.data(), y.size(), &n);
        const size_t skip = static_cast<size_t>(0.1 * outRate), len = y.size() - 2 * skip;
        const double amp = goertzelAmp(y.data() + skip, len, outRate, lower - fIn);
        const double db = 20.0 * std::log10(std::max(amp, 1e-30) / 0.5);
        CHECK(db <= -100.0, "%g -> %g image %.1f dB", inRate, outRate, db);
    }
}

static void testMusicSources(double fs) {
    const double seconds = 3.0;
    const uint64_t want = static_cast<uint64_t>(std::floor(fs * seconds));
    std::vector<float> a(want), b(want);
    uint64_t na = 0, nb = 0;
    CHECK(n60_measure_music_pink(fs, seconds, 7, a.data(), want, &na) == 0 && na == want, "pink count");
    CHECK(n60_measure_music_pink(fs, seconds, 7, b.data(), want, &nb) == 0 && a == b, "pink deterministic");
    const uint32_t period = n60_measure_music_pink_period(fs);
    CHECK(period >= fs && (period & (period - 1)) == 0 && a[0] == a[period], "pink period");
    double sum = 0;
    for (float v : a) sum += static_cast<double>(v) * v;
    CHECK(std::fabs(std::sqrt(sum / static_cast<double>(want)) - 1.0) < 0.02, "pink unit rms");
    // match to a -12 dBFS sweep with a -6 dBFS cap: pink is unit RMS so the cap decides at 5 dB crest, else the level does
    double gain = 0;
    CHECK(n60_measure_music_level_match(a.data(), want, -12.0, -6.0, &gain) == 0, "match ok");
    double sq = 0, peak = 0;
    for (float v : a) { sq += static_cast<double>(v) * v; peak = std::max(peak, static_cast<double>(std::fabs(v))); }
    const double rmsDb = 10.0 * std::log10(sq / static_cast<double>(want));
    const double peakDb = 20.0 * std::log10(peak);
    CHECK(peakDb <= -6.0 + 1e-3, "peak capped");
    CHECK(std::fabs(rmsDb - (-12.0 - 3.0103)) < 1e-3 || std::fabs(peakDb + 6.0) < 1e-3, "rms matched or cap binding");
    // a quiet-crest track is matched exactly to the sweep rms
    std::vector<float> sine(want);
    for (uint64_t i = 0; i < want; ++i) sine[i] = static_cast<float>(0.9 * std::sin(2.0 * 3.14159265358979 * 1000.0 * static_cast<double>(i) / fs));
    CHECK(n60_measure_music_level_match(sine.data(), want, -9.0103, -6.0, &gain) == 0, "sine match");
    double s2 = 0;
    for (float v : sine) s2 += static_cast<double>(v) * v;
    CHECK(std::fabs(10.0 * std::log10(s2 / static_cast<double>(want)) - (-12.0206)) < 0.01, "sine rms matched");
    std::vector<float> silent(100, 0.0f);
    CHECK(n60_measure_music_level_match(silent.data(), 100, -12.0, -6.0, &gain) == N60_MEASURE_ERR_ARGUMENT, "silent refused");
    uint64_t n = 0;
    CHECK(n60_measure_music_pink(fs, seconds, 7, a.data(), 10, &n) == N60_MEASURE_ERR_CAPACITY && n == want, "pink capacity");
}

static void testRangeCoverage(double fs) {
    const double top = std::min(20000.0, 0.45 * fs);
    // Full band: covered; sparse treble (nothing above 6 kHz): under the Q49 threshold; and the exact boundary behaviour.
    n60_measure_dualfft_range full[1] = {{10.0, 20000.0}};
    CHECK(n60_measure_range_coverage(full, 1, 30.0, top) == 1.0, "%.0f full coverage", fs);
    n60_measure_dualfft_range sparse[1] = {{10.0, 6000.0}};
    const double c = n60_measure_range_coverage(sparse, 1, 30.0, top);
    CHECK(c < N60_MEASURE_MUSIC_COVERAGE_MIN && c > 0.5, "%.0f sparse coverage %.3f", fs, c);
    n60_measure_dualfft_range holey[2] = {{500.0, top}, {10.0, 400.0}};  // unsorted, a 400..500 Hz hole of 0.32 octave
    const double h = n60_measure_range_coverage(holey, 2, 30.0, top);
    CHECK(h >= N60_MEASURE_MUSIC_COVERAGE_MIN && h < 1.0, "%.0f small hole %.3f", fs, h);
    CHECK(n60_measure_range_coverage(nullptr, 0, 30.0, top) == 0.0, "no ranges");
    CHECK(n60_measure_range_coverage(full, 1, 0.0, top) == 0.0 && n60_measure_range_coverage(full, 1, 100.0, 50.0) == 0.0, "bad band");
    CHECK(n60_measure_range_coverage(nullptr, 1, 30.0, top) == 0.0, "null with count");
    // Gaps are the complement, ascending, and a second call sizes the buffer.
    n60_measure_dualfft_range g[8];
    int32_t n = n60_measure_range_gaps(holey, 2, 20.0, top, g, 8);
    CHECK(n == 1 && g[0].low_hz == 400.0 && g[0].high_hz == 500.0, "%.0f gaps %d", fs, n);
    CHECK(n60_measure_range_gaps(holey, 2, 20.0, top, nullptr, 0) == 1, "count only");
    n = n60_measure_range_gaps(sparse, 1, 20.0, top, g, 8);
    CHECK(n == 1 && g[0].low_hz == 6000.0 && g[0].high_hz == top, "%.0f sparse gap", fs);
    n = n60_measure_range_gaps(nullptr, 0, 20.0, top, g, 8);
    CHECK(n == 1 && g[0].low_hz == 20.0 && g[0].high_hz == top, "no ranges is one gap");
    CHECK(n60_measure_range_gaps(full, 1, 20.0, top, g, 8) == 0, "no gaps");
    CHECK(n60_measure_range_gaps(full, 1, -1.0, top, g, 8) == N60_MEASURE_ERR_ARGUMENT, "bad gap band");
}

// Usage: no argument runs everything; "rate:<i>" runs the per-rate cases for kRates[i] only; "misc" runs the
// resampler and argument cases. CMake registers one ctest entry each so ctest --parallel spreads the work.
int main(int argc, char **argv) {
    const std::string mode = argc > 1 ? argv[1] : "all";
    const bool doMisc = mode == "all" || mode == "misc";
    for (size_t ri = 0; ri < sizeof(kRates) / sizeof(kRates[0]); ++ri) {
        const double fs = kRates[ri];
        if (mode != "all" && mode != "rate:" + std::to_string(ri)) continue;
        testRoom(fs);
        testEssAgreement(fs);
        testSparseMusic(fs);
        testDrift(fs, 100.0);
        testDrift(fs, -100.0);
        testNoise(fs);
        testMusicSources(fs);
        testRangeCoverage(fs);
    }
    if (doMisc) {
    testResampler(44100, 384000);
    testResampler(384000, 44100);
    testResampler(48000, 96000);
    testResampler(96000, 44100);
    testResampler(44100, 48000);
    testResampler(352800, 192000);
    {   // equal rates copy; counts; bad arguments
        std::vector<float> x(100, 0.25f), y(100);
        uint64_t n = 0;
        CHECK(n60_measure_resample(x.data(), 100, 48000, 48000, y.data(), 100, &n) == 0 && n == 100 && y[7] == 0.25f, "copy");
        CHECK(n60_measure_resample(x.data(), 100, 48000, 96000, y.data(), 100, &n) == N60_MEASURE_ERR_CAPACITY && n == 200, "capacity");
        CHECK(n60_measure_resample(x.data(), 100, 1000, 48000, y.data(), 100, &n) == N60_MEASURE_ERR_ARGUMENT, "bad rate");
    }
    {   // mean of the channels
        const float in[6] = {1, 3, -1, 1, 0.5f, 0.5f};
        float out[3] = {};
        CHECK(n60_measure_mix_to_mono(in, 3, 2, out) == 0 && out[0] == 2.0f && out[1] == 0.0f && out[2] == 0.5f, "mono mix");
        CHECK(n60_measure_mix_to_mono(in, 3, 0, out) == N60_MEASURE_ERR_ARGUMENT, "mono channels");
    }
    CHECK(n60_measure_dualfft_frame_size(44100, 0.5) == 32768 && n60_measure_dualfft_frame_size(384000, 0.5) == 262144, "frame sizes");
    }
    if (failures == 0) std::puts("test_measure_dualfft: ok");
    return failures == 0 ? 0 : 1;
}
