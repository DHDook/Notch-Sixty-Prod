// E11 S12: behavioural harness for distortion and compression against level and the multitone (n60/measure.h v8) at
// the eight standard rates.
//
// References written here, not taken from the code under test:
//   - the owner's plan (E11 G3, 7 Dec 2026): -30, -24, -18, -12, -6 dBFS, never above N60_MEASURE_LEVEL_CAP_DBFS;
//   - a soft-clipping speaker y = tanh(a x) / a: for a sine of amplitude A the third harmonic re the fundamental is
//     (a A)^2 / 12 to first order (tanh x = x - x^3 / 3 + ..., sin^3 = (3 sin - sin 3) / 4), so with a = 3.09 THD is
//     about 0.31 % at -24 dBFS, 1.26 % at -18 and 5 % at -12: the series must stop at -12 and report -18 as clean;
//   - multitone: a linear system leaves the gaps empty (a periodic Blackman-Harris window leaks only +-3 bins); a sine
//     injected 40 dB under the tones in one gap reads -40 dB there.
// The reference-lab case plays every step through n60_measure_room_capture (room IR, latency, noise) and runs the real
// deconvolution and distortion analysis on it.
#include <algorithm>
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
static const double kDrive = 3.09;  // tanh(a x) / a

static n60_measure_level_params levelDefaults() {
    n60_measure_level_params p{};
    n60_measure_level_defaults(&p);
    return p;
}

static void testPlan() {
    n60_measure_level_params p = levelDefaults();
    CHECK(p.start_dbfs == -30.0 && p.step_db == 6.0 && p.cap_dbfs == N60_MEASURE_LEVEL_CAP_DBFS, "defaults");
    CHECK(p.thd_stop_percent == 3.0 && p.compression_stop_db == 1.0, "stop defaults");
    double levels[N60_MEASURE_LEVEL_MAX_STEPS];
    uint32_t n = 0;
    CHECK(n60_measure_level_plan(&p, levels, N60_MEASURE_LEVEL_MAX_STEPS, &n) == N60_MEASURE_OK, "plan");
    const double want[] = {-30, -24, -18, -12, -6};
    CHECK(n == 5, "plan count %u", n);
    for (uint32_t i = 0; i < n && i < 5; ++i) CHECK(levels[i] == want[i], "plan %u = %g", i, levels[i]);
    CHECK(n60_measure_level_plan(&p, levels, 3, &n) == N60_MEASURE_ERR_CAPACITY, "capacity");

    n60_measure_level_params high = p;
    high.cap_dbfs = -3.0;
    CHECK(n60_measure_level_plan(&high, levels, N60_MEASURE_LEVEL_MAX_STEPS, &n) == N60_MEASURE_ERR_LEVEL_CAP, "cap above");
    n60_measure_level_params odd = p;
    odd.step_db = 7.0;  // -30, -23, -16, -9: -2 would pass the cap
    CHECK(n60_measure_level_plan(&odd, levels, N60_MEASURE_LEVEL_MAX_STEPS, &n) == N60_MEASURE_OK && n == 4 &&
              levels[3] == -9.0, "uneven step stops under cap");
    n60_measure_level_params bad = p;
    bad.struct_size = 4;
    CHECK(n60_measure_level_plan(&bad, levels, N60_MEASURE_LEVEL_MAX_STEPS, &n) == N60_MEASURE_ERR_ARGUMENT, "size");
    bad = p;
    bad.step_db = 0.0;
    CHECK(n60_measure_level_plan(&bad, levels, N60_MEASURE_LEVEL_MAX_STEPS, &n) == N60_MEASURE_ERR_ARGUMENT, "step 0");

    n60_measure_level_step s{};
    CHECK(n60_measure_level_assess_step(&p, -5.0, nullptr, nullptr, 0, nullptr, nullptr, 0, nullptr, &s) ==
              N60_MEASURE_ERR_LEVEL_CAP, "step above cap refused");
    CHECK(n60_measure_level_band_centre_hz(0) == 31.25 && n60_measure_level_band_centre_hz(5) == 1000.0 &&
              n60_measure_level_band_centre_hz(9) == 16000.0 && n60_measure_level_band_centre_hz(10) == 0.0, "bands");
}

// Assessment on hand-made curves: THD at the threshold, NO_DATA points ignored, compression per band, band floor.
static void testAssessCurves() {
    n60_measure_level_params p = levelDefaults();
    std::vector<double> f, thd, delta;
    for (int i = 0; i < 120; ++i) f.push_back(20.0 * std::pow(2.0, i / 12.0));  // 20 Hz .. ~20 kHz, 12 per octave
    thd.assign(f.size(), 20.0 * std::log10(0.01));                            // 1 %
    thd[40] = 20.0 * std::log10(0.031);                                        // 3.1 % at one point
    thd[41] = N60_MEASURE_NO_DATA_DB;
    n60_measure_level_step s{};
    double bands[N60_MEASURE_LEVEL_BANDS];
    CHECK(n60_measure_level_assess_step(&p, -18.0, f.data(), thd.data(), (uint32_t)f.size(), nullptr, nullptr, 0, bands,
                                        &s) == N60_MEASURE_OK, "assess thd");
    CHECK(std::fabs(s.max_thd_percent - 3.1) < 1e-9 && s.max_thd_hz == f[40], "thd max %g at %g", s.max_thd_percent, s.max_thd_hz);
    CHECK(s.stop_flags == N60_MEASURE_LEVEL_STOP_THD, "thd stop flags %u", s.stop_flags);
    CHECK(s.thd_points == f.size() - 1, "NO_DATA skipped (%u)", s.thd_points);
    CHECK(bands[3] == N60_MEASURE_NO_DATA_DB && s.max_compression_db == 0.0, "no delta, no compression");

    // Out-of-band THD does not count.
    n60_measure_level_params narrow = p;
    narrow.low_hz = 1000.0;
    CHECK(n60_measure_level_assess_step(&narrow, -18.0, f.data(), thd.data(), (uint32_t)f.size(), nullptr, nullptr, 0,
                                        nullptr, &s) == N60_MEASURE_OK && s.stop_flags == 0 && s.max_thd_percent < 1.01,
          "band excludes the 3.1 %% point (f = %g)", f[40]);

    // Compression: 0.4 dB everywhere, 1.2 dB in the 125 Hz octave (88 .. 177 Hz).
    delta.assign(f.size(), -0.4);
    for (size_t i = 0; i < f.size(); ++i) if (f[i] >= 125.0 / std::sqrt(2.0) && f[i] < 125.0 * std::sqrt(2.0)) delta[i] = -1.2;
    thd.assign(f.size(), N60_MEASURE_NO_DATA_DB);
    CHECK(n60_measure_level_assess_step(&p, -12.0, f.data(), thd.data(), (uint32_t)f.size(), f.data(), delta.data(),
                                        (uint32_t)f.size(), bands, &s) == N60_MEASURE_OK, "assess compression");
    CHECK(std::fabs(s.max_compression_db - 1.2) < 1e-9 && s.max_compression_hz == 125.0, "compression %g at %g",
          s.max_compression_db, s.max_compression_hz);
    CHECK(s.stop_flags == N60_MEASURE_LEVEL_STOP_COMPRESSION && s.thd_points == 0, "compression flag %u", s.stop_flags);
    CHECK(std::fabs(bands[5] - 0.4) < 1e-9, "1 kHz band %g", bands[5]);

    // A band with fewer points than min_band_points reports nothing.
    const double fewF[] = {120.0, 130.0};
    const double fewD[] = {-5.0, -5.0};
    CHECK(n60_measure_level_assess_step(&p, -12.0, nullptr, nullptr, 0, fewF, fewD, 2, bands, &s) == N60_MEASURE_OK &&
              s.stop_flags == 0 && bands[2] == N60_MEASURE_NO_DATA_DB, "two points are not a band");
}

static void testVerdict() {
    n60_measure_level_params p = levelDefaults();
    n60_measure_level_step steps[5]{};
    const double lv[] = {-30, -24, -18, -12, -6};
    for (int i = 0; i < 5; ++i) steps[i].level_dbfs = lv[i];
    n60_measure_level_verdict v{};
    CHECK(n60_measure_level_verdict_of(&p, steps, 5, &v) == N60_MEASURE_OK, "verdict");
    CHECK(v.stop_index == -1 && v.reached_cap == 1 && v.clean_level_dbfs == -6.0 && v.steps_run == 5, "clean to cap");
    CHECK(n60_measure_level_verdict_of(&p, steps, 3, &v) == N60_MEASURE_OK && v.reached_cap == 0 &&
              v.clean_level_dbfs == -18.0, "partial run");
    steps[3].stop_flags = N60_MEASURE_LEVEL_STOP_COMPRESSION;
    steps[4].stop_flags = N60_MEASURE_LEVEL_STOP_THD;
    CHECK(n60_measure_level_verdict_of(&p, steps, 5, &v) == N60_MEASURE_OK && v.stop_index == 3 && v.steps_run == 4 &&
              v.stop_flags == N60_MEASURE_LEVEL_STOP_COMPRESSION && v.clean_level_dbfs == -18.0 && v.reached_cap == 0,
          "stop at -12, clean -18");
    steps[0].stop_flags = N60_MEASURE_LEVEL_STOP_THD;
    CHECK(n60_measure_level_verdict_of(&p, steps, 5, &v) == N60_MEASURE_OK && v.stop_index == 0 &&
              v.clean_level_dbfs == N60_MEASURE_NO_DATA_DB, "first step stopped");
    std::swap(steps[1], steps[2]);
    CHECK(n60_measure_level_verdict_of(&p, steps, 5, &v) == N60_MEASURE_ERR_ARGUMENT, "must ascend");
    CHECK(n60_measure_level_verdict_of(&p, steps, 0, &v) == N60_MEASURE_OK && v.steps_run == 0 && v.stop_index == -1,
          "empty");
}

// Reference lab: each planned step's sweep through a soft-clipping speaker, then the reference room; real
// deconvolution and distortion analysis; the series stops at -12 with -18 clean.
static void testReferenceLabSeries(double rate) {
    n60_measure_level_params lp = levelDefaults();
    lp.low_hz = 100.0;
    lp.high_hz = 5000.0;  // H3 of the top point stays well inside the sweep band
    double levels[N60_MEASURE_LEVEL_MAX_STEPS];
    uint32_t count = 0;
    CHECK(n60_measure_level_plan(&lp, levels, N60_MEASURE_LEVEL_MAX_STEPS, &count) == N60_MEASURE_OK, "plan %.0f", rate);

    n60_measure_room_params room{};
    n60_measure_room_defaults(rate, &room);
    room.latency_seconds = 0.01;
    room.noise_dbfs = -110.0;
    room.noise_seed = 7;
    // Room modes stay on: THD is the harmonic at k f over the linear response at f, so the room's ripple between f and
    // 3 f spreads the curve around the speaker's own THD. The first-order check below uses the band median.

    std::vector<n60_measure_level_step> steps;
    std::vector<double> refFreq, refFund;
    for (uint32_t s = 0; s < count; ++s) {
        n60_measure_ess_params ess{rate, 20.0, std::min(20000.0, 0.45 * rate), 1.5, levels[s], 0.02, 1};
        n60_measure_ess_info info{};
        CHECK(n60_measure_ess_describe(&ess, &info) == N60_MEASURE_OK, "describe");
        std::vector<float> sweep(info.frame_count);
        CHECK(n60_measure_ess_generate(&ess, sweep.data(), sweep.size(), &info) == N60_MEASURE_OK, "sweep");
        std::vector<float> driven(sweep.size());
        for (size_t i = 0; i < sweep.size(); ++i) driven[i] = (float)(std::tanh(kDrive * sweep[i]) / kDrive);
        uint64_t capLen = 0;
        CHECK(n60_measure_room_capture_length(&room, driven.size(), &capLen) == N60_MEASURE_OK, "cap len");
        std::vector<float> capture(capLen);
        uint64_t got = 0;
        CHECK(n60_measure_room_capture(&room, driven.data(), driven.size(), capture.data(), capture.size(), &got) ==
                  N60_MEASURE_OK, "room capture");
        uint64_t tsize = 0;
        n60_measure_transform_size(got, &tsize);
        std::vector<float> response(tsize);
        uint64_t rcount = 0;
        CHECK(n60_measure_deconvolve(sweep.data(), sweep.size(), capture.data(), got, 1e-6, response.data(),
                                     response.size(), &rcount) == N60_MEASURE_OK, "deconvolve %.0f", rate);
        n60_measure_distortion_params dp{};
        n60_measure_distortion_defaults(rate, &info, ess.start_hz, ess.end_hz, &dp);
        const uint32_t cap = 256;
        std::vector<double> f(cap), fund(cap), thd(cap), h[4];
        double *hp[4];
        for (int k = 0; k < 4; ++k) { h[k].resize(cap); hp[k] = h[k].data(); }
        n60_measure_distortion_info di{};
        CHECK(n60_measure_distortion_analyze(&dp, response.data(), rcount, f.data(), fund.data(), hp, thd.data(), cap, &di) ==
                  N60_MEASURE_OK, "distortion %.0f", rate);
        f.resize(di.point_count);
        fund.resize(di.point_count);
        thd.resize(di.point_count);
        std::vector<double> delta;
        if (s == 0) {
            refFreq = f;
            refFund = fund;
        } else {
            delta.resize(f.size());
            for (size_t i = 0; i < f.size(); ++i) delta[i] = fund[i] - refFund[i];
        }
        n60_measure_level_step st{};
        CHECK(n60_measure_level_assess_step(&lp, levels[s], f.data(), thd.data(), (uint32_t)f.size(),
                                            s == 0 ? nullptr : f.data(), s == 0 ? nullptr : delta.data(),
                                            s == 0 ? 0u : (uint32_t)delta.size(), nullptr, &st) == N60_MEASURE_OK,
              "assess %.0f", rate);
        // First-order prediction (a A)^2 / 12 at the sweep's peak amplitude.
        const double amp = std::pow(10.0, levels[s] / 20.0);
        const double predicted = 100.0 * (kDrive * amp) * (kDrive * amp) / 12.0;
        std::vector<double> inBand;
        for (size_t i = 0; i < f.size(); ++i) {
            if (f[i] >= lp.low_hz && f[i] <= lp.high_hz && thd[i] > N60_MEASURE_NO_DATA_DB + 1.0) {
                inBand.push_back(100.0 * std::pow(10.0, thd[i] / 20.0));
            }
        }
        std::sort(inBand.begin(), inBand.end());
        const double median = inBand.empty() ? 0.0 : inBand[inBand.size() / 2];
        // First order holds while a A is small (to -18 dBFS); at -12 the higher terms pull THD under the prediction.
        if (levels[s] <= -18.0) CHECK(std::fabs(median - predicted) < 0.25 * predicted + 0.02, "%.0f at %g dBFS median THD %g %% vs %g %%", rate,
              levels[s], median, predicted);
        CHECK(st.max_thd_percent >= median, "max >= median");
        steps.push_back(st);
        if (st.stop_flags != 0) break;  // the runner never plays the next step
    }
    n60_measure_level_verdict v{};
    CHECK(n60_measure_level_verdict_of(&lp, steps.data(), (uint32_t)steps.size(), &v) == N60_MEASURE_OK, "verdict %.0f", rate);
    CHECK(v.stop_index == 3 && (v.stop_flags & N60_MEASURE_LEVEL_STOP_THD) != 0, "%.0f stop index %d flags %u", rate,
          v.stop_index, v.stop_flags);
    CHECK(v.clean_level_dbfs == -18.0 && v.reached_cap == 0, "%.0f clean %g", rate, v.clean_level_dbfs);
    if (steps.size() > 3) {
        // tanh compresses the fundamental by about (a A)^2 / 4 at -12: about 1.4 dB.
        CHECK(steps[3].max_compression_db > 1.0 && steps[3].max_compression_db < 2.0, "%.0f compression %g", rate,
              steps[3].max_compression_db);
        CHECK(steps[2].max_compression_db < 0.6, "%.0f -18 compression %g", rate, steps[2].max_compression_db);
    }
}

static n60_measure_multitone_params multitone(double rate, double peak) {
    n60_measure_multitone_params p{};
    n60_measure_multitone_defaults(rate, peak, &p);
    return p;
}

static void testMultitoneTones(double rate) {
    n60_measure_multitone_params p = multitone(rate, -18.0);
    CHECK(p.period_frames >= rate && p.period_frames < 2.0 * rate + 4096.0, "%.0f period %u", rate, p.period_frames);
    CHECK(n60_measure_multitone_period(rate) == p.period_frames, "period fn");
    std::vector<uint32_t> bins(N60_MEASURE_MULTITONE_MAX_TONES);
    uint32_t n = 0;
    CHECK(n60_measure_multitone_tones(&p, bins.data(), (uint32_t)bins.size(), &n) == N60_MEASURE_OK, "tones");
    CHECK(n >= 20 && n <= 31, "%.0f tone count %u", rate, n);
    const double df = rate / p.period_frames;
    for (uint32_t i = 0; i < n; ++i) {
        CHECK(bins[i] % 2 == 1, "odd bin %u", bins[i]);
        if (i > 0) CHECK(bins[i] >= bins[i - 1] + 2 * p.guard_bins + 3, "spacing");
        CHECK(bins[i] * df >= 19.0 && bins[i] * df <= 20001.0, "%.0f tone %g Hz", rate, bins[i] * df);
    }
    CHECK(n60_measure_multitone_tones(&p, bins.data(), 3, &n) == N60_MEASURE_ERR_CAPACITY, "capacity");
    n60_measure_multitone_params bad = p;
    bad.period_frames = 5000;
    CHECK(n60_measure_multitone_tones(&bad, bins.data(), (uint32_t)bins.size(), &n) == N60_MEASURE_ERR_ARGUMENT, "pow2");
    bad = p;
    bad.peak_dbfs = 1.0;
    CHECK(n60_measure_multitone_tones(&bad, bins.data(), (uint32_t)bins.size(), &n) == N60_MEASURE_ERR_ARGUMENT, "peak");
}

static std::vector<float> periods(const std::vector<float> &one, uint32_t count) {
    std::vector<float> out;
    out.reserve(one.size() * count);
    for (uint32_t i = 0; i < count; ++i) out.insert(out.end(), one.begin(), one.end());
    return out;
}

static void testMultitoneLinearAndSpur(double rate) {
    n60_measure_multitone_params p = multitone(rate, -18.0);
    const uint32_t N = p.period_frames;
    std::vector<float> one(N), again(N);
    double rms = 0.0;
    CHECK(n60_measure_multitone_generate(&p, one.data(), one.size(), &rms) == N60_MEASURE_OK, "generate");
    CHECK(n60_measure_multitone_generate(&p, again.data(), again.size(), nullptr) == N60_MEASURE_OK && one == again,
          "deterministic");
    float peak = 0.0f;
    for (float v : one) peak = std::max(peak, std::fabs(v));
    CHECK(std::fabs(20.0 * std::log10(peak) + 18.0) < 1e-4, "%.0f peak %g dBFS", rate, 20.0 * std::log10(peak));
    CHECK(rms < -18.0 && rms > -32.0, "%.0f rms %g", rate, rms);
    n60_measure_multitone_params other = p;
    other.seed = 2;
    CHECK(n60_measure_multitone_generate(&other, again.data(), again.size(), nullptr) == N60_MEASURE_OK && one != again,
          "seed changes phases");

    const uint32_t cap = N60_MEASURE_MULTITONE_MAX_TONES;
    std::vector<double> f(cap), tone(cap), dn(cap);
    n60_measure_multitone_info info{};
    std::vector<float> capture = periods(one, 3);
    for (float &v : capture) v *= 0.5f;  // a linear speaker 6 dB down
    CHECK(n60_measure_multitone_analyze(&p, capture.data(), capture.size(), N, 2, f.data(), tone.data(), dn.data(), cap,
                                        &info) == N60_MEASURE_OK, "analyze linear");
    CHECK(info.gap_count + 1 == info.tone_count && info.periods_used == 2, "info");
    double worst = -1e9;
    for (uint32_t i = 0; i < info.gap_count; ++i) worst = std::max(worst, dn[i]);
    CHECK(worst < -100.0, "%.0f linear gap floor %g dB", rate, worst);
    // Every tone is the same amplitude: tone_db is the same everywhere.
    CHECK(std::fabs(tone[0] - tone[info.gap_count - 1]) < 0.01, "flat tones");
    CHECK(n60_measure_multitone_analyze(&p, capture.data(), capture.size(), N, 3, f.data(), tone.data(), dn.data(), cap,
                                        &info) == N60_MEASURE_ERR_SIZE, "too few periods");

    // A sine 40 dB under the tones, on an even bin in the middle of gap g.
    std::vector<uint32_t> bins(cap);
    uint32_t nt = 0;
    n60_measure_multitone_tones(&p, bins.data(), cap, &nt);
    const uint32_t g = nt / 2;
    uint32_t spur = (bins[g] + bins[g + 1]) / 2;
    if (spur % 2) ++spur;
    const double spurAmp = std::pow(10.0, (tone[g] - 40.0) / 20.0);  // tone_db is re a full-scale sine
    for (size_t i = 0; i < capture.size(); ++i) {
        capture[i] += (float)(spurAmp * std::sin(2.0 * kPi * (double)spur * (double)(i % N) / N));
    }
    CHECK(n60_measure_multitone_analyze(&p, capture.data(), capture.size(), N, 2, f.data(), tone.data(), dn.data(), cap,
                                        &info) == N60_MEASURE_OK, "analyze spur");
    CHECK(std::fabs(dn[g] + 40.0) < 0.3, "%.0f spur reads %g dB", rate, dn[g]);
    CHECK(dn[g - 1] < -100.0 && dn[g + 1] < -100.0, "neighbours clean");
    CHECK(f[g] > bins[g] * rate / N && f[g] < bins[g + 1] * rate / N, "gap frequency");
}

// Reference lab: a soft-clipping speaker in the reference room with a 30 ppm fast microphone clock; the gaps fill as the
// level rises and stay low at the bottom step.
static void testMultitoneReferenceLab(double rate) {
    n60_measure_room_params room{};
    n60_measure_room_defaults(rate, &room);
    room.latency_seconds = 0.02;
    room.drift_ppm = 30.0;
    room.noise_dbfs = -110.0;
    room.noise_seed = 3;
    double previous = -1e9;
    for (double level : {-30.0, -18.0, -6.0}) {
        n60_measure_multitone_params p = multitone(rate, level);
        const uint32_t N = p.period_frames;
        std::vector<float> one(N);
        CHECK(n60_measure_multitone_generate(&p, one.data(), one.size(), nullptr) == N60_MEASURE_OK, "generate");
        std::vector<float> drive = periods(one, 4);
        for (float &v : drive) v = (float)(std::tanh(kDrive * v) / kDrive);
        uint64_t capLen = 0;
        n60_measure_room_capture_length(&room, drive.size(), &capLen);
        std::vector<float> capture(capLen);
        uint64_t got = 0;
        CHECK(n60_measure_room_capture(&room, drive.data(), drive.size(), capture.data(), capture.size(), &got) ==
                  N60_MEASURE_OK, "capture");
        const uint32_t cap = N60_MEASURE_MULTITONE_MAX_TONES;
        std::vector<double> f(cap), tone(cap), dn(cap);
        n60_measure_multitone_info info{};
        CHECK(n60_measure_multitone_analyze(&p, capture.data(), got, N, 2, f.data(), tone.data(), dn.data(), cap, &info) ==
                  N60_MEASURE_OK, "%.0f analyze %g", rate, level);
        if (level == -30.0) CHECK(info.total_dn_db < -45.0, "%.0f low-level TD+N %g dB", rate, info.total_dn_db);
        CHECK(info.total_dn_db > previous + 6.0, "%.0f TD+N rises with level (%g after %g)", rate, info.total_dn_db, previous);
        previous = info.total_dn_db;
    }
}

int main() {
    testPlan();
    testAssessCurves();
    testVerdict();
    for (double rate : kRates) {
        testReferenceLabSeries(rate);
        testMultitoneTones(rate);
        testMultitoneLinearAndSpur(rate);
        testMultitoneReferenceLab(rate);
    }
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("measure level: all checks passed\n");
    return 0;
}
