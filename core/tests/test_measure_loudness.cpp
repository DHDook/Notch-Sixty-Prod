// E21 S15 part 3b (G96): the programme loudness meter (BS.1770-4 / EBU R128) and the spectrum display shaping in the
// core, at the eight standard rates. Mirrors the Swift LoudnessMeterTests and SpectrumDisplayProcessorTests the maths
// moved from, plus parity of the interleaved and planar paths and the NaN-input contract.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <vector>

#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...)                                              \
    do {                                                              \
        if (!(cond)) {                                                \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);                        \
            std::fprintf(stderr, "\n");                               \
            ++failures;                                               \
        }                                                             \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

struct Meter {
    n60_measure_loudness_meter *m = nullptr;
    Meter(double rate, std::vector<double> weights) {
        CHECK(n60_measure_loudness_create(rate, weights.data(), uint32_t(weights.size()), &m) == N60_MEASURE_OK && m,
              "create %g", rate);
    }
    ~Meter() { n60_measure_loudness_destroy(m); }
    n60_measure_loudness_readout read(bool exact = false) {
        n60_measure_loudness_readout r{};
        r.structSize = sizeof r;
        CHECK(n60_measure_loudness_read(m, exact ? 1 : 0, &r) == N60_MEASURE_OK, "read");
        return r;
    }
};

// Interleaved tone: amplitude per channel (0 = silent), `stride` floats a frame.
static std::vector<float> tone(double rate, double seconds, const std::vector<double> &amplitudes, uint32_t stride,
                               double frequency = 997) {
    const size_t frames = size_t(seconds * rate);
    std::vector<float> x(frames * stride, 0.0f);
    for (size_t n = 0; n < frames; ++n) {
        const double s = std::sin(2 * kPi * frequency * double(n) / rate);
        for (size_t c = 0; c < amplitudes.size(); ++c) x[n * stride + c] = float(amplitudes[c] * s);
    }
    return x;
}

static double amp(double dbfs) { return std::pow(10.0, dbfs / 20); }

static void testKWeighting() {
    double s[5], h[5];
    CHECK(n60_measure_kweighting_design(48000, s, h) == N60_MEASURE_OK, "design");
    // ITU-R BS.1770-4 Tables 1 and 2 (48 kHz).
    const double shelf[5] = {1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585};
    const double hp[5] = {1, -2, 1, -1.99004745483398, 0.99007225036621};
    for (int i = 0; i < 5; ++i) {
        CHECK(std::fabs(s[i] - shelf[i]) < 1e-9, "shelf[%d] %.12f", i, s[i]);
        CHECK(std::fabs(h[i] - hp[i]) < 1e-9, "hp[%d] %.12f", i, h[i]);
    }
    CHECK(n60_measure_kweighting_design(0, s, h) == N60_MEASURE_ERR_ARGUMENT, "rate 0");
}

static void testWeightsAndConversions() {
    CHECK(n60_measure_loudness_channel_weight(30, 0, 0) == 1, "front");
    CHECK(n60_measure_loudness_channel_weight(110, 0, 0) == N60_MEASURE_LOUDNESS_SURROUND_WEIGHT, "surround");
    CHECK(n60_measure_loudness_channel_weight(-135, 0, 0) == N60_MEASURE_LOUDNESS_SURROUND_WEIGHT, "rear (sign)");
    CHECK(n60_measure_loudness_channel_weight(60, 0, 0) == 1, "60 degrees is front");
    CHECK(n60_measure_loudness_channel_weight(135, 45, 0) == 1, "height");
    CHECK(n60_measure_loudness_channel_weight(0, 0, 1) == 0, "LFE");
    const double p = n60_measure_loudness_to_power(-23);
    CHECK(std::fabs(n60_measure_loudness_from_power(p) + 23) < 1e-12, "round trip");
    CHECK(std::fabs(n60_measure_loudness_from_power(1) - N60_MEASURE_LOUDNESS_OFFSET_LU) < 1e-15, "offset");
}

static void testToneAtEveryRate() {
    for (double rate : kRates) {
        // EBU Tech 3341 case 1: a stereo 997 Hz sine at -23 dBFS for 20 s reads M, S and I of -23 LUFS (+-0.1).
        Meter meter(rate, {1, 1});
        CHECK(n60_measure_loudness_sub_block_frames(meter.m) == uint32_t(std::lround(rate * 0.1)), "%g: sub-block", rate);
        const auto x = tone(rate, 20, {amp(-23), amp(-23)}, 2);
        CHECK(n60_measure_loudness_process_interleaved(meter.m, x.data(), 2, x.size() / 2) == N60_MEASURE_OK, "process");
        const auto r = meter.read(true);
        CHECK(std::fabs(r.momentary + 23) < 0.1, "%g: momentary %g", rate, r.momentary);
        CHECK(std::fabs(r.shortTerm + 23) < 0.1, "%g: short-term %g", rate, r.shortTerm);
        CHECK(std::fabs(r.integrated + 23) < 0.1, "%g: integrated %g", rate, r.integrated);
        CHECK(r.range >= 0 && r.range < 0.1, "%g: range %g", rate, r.range);
        CHECK(std::fabs(r.momentaryMax + 23) < 0.1 && std::fabs(r.shortTermMax + 23) < 0.1, "%g: maxima", rate);
        CHECK(r.gapped == 0, "%g: not gapped", rate);
        // 20 s is 200 sub-blocks: 197 momentary blocks, read as (197 + 3) x 0.1 s.
        CHECK(std::fabs(r.measuredSeconds - 20) < 1e-9, "%g: measured %g", rate, r.measuredSeconds);
        // The histogram readout is within one 0.01 dB bin of the exact sort.
        Meter fast(rate, {1, 1});
        n60_measure_loudness_process_interleaved(fast.m, x.data(), 2, x.size() / 2);
        const auto q = fast.read(false);
        CHECK(std::fabs(q.integrated - r.integrated) <= 0.01 && std::fabs(q.range - r.range) <= 0.02, "%g: histogram", rate);
    }
}

static void testPlanarMatchesInterleavedAndWeights() {
    for (double rate : kRates) {
        // Four floats a frame (in L, in R, out L, out R) read in place against planar copies of the last two.
        const auto x = tone(rate, 5, {amp(-30), amp(-30), amp(-20), amp(-26)}, 4);
        const size_t frames = x.size() / 4;
        std::vector<float> l(frames), r(frames);
        for (size_t n = 0; n < frames; ++n) { l[n] = x[n * 4 + 2]; r[n] = x[n * 4 + 3]; }
        Meter strided(rate, {1, 1}), planar(rate, {1, 1});
        n60_measure_loudness_process_interleaved(strided.m, x.data() + 2, 4, frames);
        const float *planes[2] = {l.data(), r.data()};
        n60_measure_loudness_process_planar(planar.m, planes, 2, frames);
        const auto a = strided.read(true), b = planar.read(true);
        CHECK(a.momentary == b.momentary && a.integrated == b.integrated && a.shortTerm == b.shortTerm, "%g: strided", rate);

        // An LFE (weight 0) channel changes nothing; a surround channel counts +1.5 dB.
        const auto five = tone(rate, 5, {amp(-23), amp(-23), amp(-6)}, 3);
        Meter withLfe(rate, {1, 1, 0}), plain(rate, {1, 1});
        n60_measure_loudness_process_interleaved(withLfe.m, five.data(), 3, five.size() / 3);
        n60_measure_loudness_process_interleaved(plain.m, five.data(), 3, five.size() / 3);
        CHECK(withLfe.read(true).integrated == plain.read(true).integrated, "%g: LFE ignored", rate);
        Meter surround(rate, {N60_MEASURE_LOUDNESS_SURROUND_WEIGHT}), front(rate, {1});
        const auto mono = tone(rate, 5, {amp(-23)}, 1);
        n60_measure_loudness_process_interleaved(surround.m, mono.data(), 1, mono.size());
        n60_measure_loudness_process_interleaved(front.m, mono.data(), 1, mono.size());
        const double lift = surround.read(true).integrated - front.read(true).integrated;
        CHECK(std::fabs(lift - 10 * std::log10(N60_MEASURE_LOUDNESS_SURROUND_WEIGHT)) < 1e-6, "%g: surround %g", rate, lift);
    }
}

// Splitting the input differently, including splits that straddle a 100 ms sub-block, gives bit-identical readouts.
static void testDeterministicAcrossChunks() {
    for (double rate : kRates) {
        const auto x = tone(rate, 6, {amp(-20), amp(-27)}, 2, 440);
        const size_t frames = x.size() / 2;
        Meter whole(rate, {1, 1}), chunked(rate, {1, 1});
        n60_measure_loudness_process_interleaved(whole.m, x.data(), 2, frames);
        const size_t sizes[] = {1, 511, 4800, 17, size_t(rate * 0.1) + 3, 64};
        size_t at = 0, k = 0;
        while (at < frames) {
            const size_t n = std::min(sizes[k++ % 6], frames - at);
            n60_measure_loudness_process_interleaved(chunked.m, x.data() + at * 2, 2, n);
            at += n;
        }
        const auto a = whole.read(true), b = chunked.read(true);
        CHECK(a.momentary == b.momentary && a.shortTerm == b.shortTerm && a.integrated == b.integrated &&
                  a.range == b.range && a.momentaryMax == b.momentaryMax,
              "%g: chunking changed the readout", rate);
    }
}

static void testGating() {
    const double loud = n60_measure_loudness_to_power(-23), quiet = n60_measure_loudness_to_power(-36),
                 silent = n60_measure_loudness_to_power(-75);
    std::vector<double> blocks(60, loud);
    blocks.insert(blocks.end(), 40, quiet);
    blocks.insert(blocks.end(), 40, silent);
    // -36 LUFS is under the -10 LU relative gate of the -23 / -36 mean; -75 under the absolute gate.
    CHECK(std::fabs(n60_measure_loudness_integrated(blocks.data(), blocks.size()) + 23) < 1e-9, "relative gate");
    const double two[2] = {silent, silent};
    CHECK(std::isnan(n60_measure_loudness_integrated(two, 2)), "all silent");
    CHECK(std::isnan(n60_measure_loudness_integrated(nullptr, 0)), "empty");
    // Range: windows evenly from -30 to -10 LUFS; 95th minus 10th percentile of the kept (all pass the -20 LU gate
    // of their power mean, about -14.4 LUFS, only down to -34.4).
    std::vector<double> windows;
    for (int i = 0; i <= 200; ++i) windows.push_back(n60_measure_loudness_to_power(-30 + 0.1 * i));
    const double range = n60_measure_loudness_range(windows.data(), windows.size());
    CHECK(std::fabs(range - (0.95 - 0.10) * 20) < 1e-9, "range %g", range);
    const double one = loud;
    CHECK(n60_measure_loudness_range(&one, 1) == 0, "one window");
    CHECK(std::isnan(n60_measure_loudness_range(two, 2)), "range silent");
}

static void testHistoryTrimDiscontinuityAndReset() {
    Meter meter(48000, {1, 1});
    CHECK(n60_measure_loudness_history_limit(meter.m) == N60_MEASURE_LOUDNESS_MAX_HISTORY, "default limit");
    n60_measure_loudness_set_history_limit(meter.m, 100);
    for (int i = 0; i < 1200; ++i)
        n60_measure_loudness_append_synthetic(meter.m, n60_measure_loudness_to_power(-23), n60_measure_loudness_to_power(-24));
    const auto before = meter.read();
    CHECK(std::fabs(before.integrated + 23) < 0.01, "before %g", before.integrated);
    for (int i = 0; i < 1200; ++i)
        n60_measure_loudness_append_synthetic(meter.m, n60_measure_loudness_to_power(-13), n60_measure_loudness_to_power(-14));
    const auto after = meter.read();
    // The ring keeps exactly the newest `limit` entries, all -13 by now, and the readout kept refreshing past the trim.
    CHECK(std::fabs(after.integrated + 13) < 0.01, "after the trim %g", after.integrated);
    CHECK(std::fabs(after.measuredSeconds - (100 + 3) * 0.1) < 1e-9, "trimmed %g", after.measuredSeconds);

    const auto x = tone(48000, 2, {amp(-23), amp(-23)}, 2);
    n60_measure_loudness_process_interleaved(meter.m, x.data(), 2, x.size() / 2);
    n60_measure_loudness_mark_discontinuity(meter.m, 1);
    auto r = meter.read();
    CHECK(r.gapped == 1 && std::isnan(r.momentary) && std::isnan(r.shortTerm) && std::isfinite(r.integrated), "gap");
    n60_measure_loudness_reset(meter.m);
    r = meter.read();
    CHECK(r.gapped == 0 && std::isnan(r.integrated) && std::isnan(r.momentaryMax) && r.measuredSeconds == 0, "reset");
}

static void testNaNInput() {
    // A NaN poisons the filters and the current windows until a discontinuity; the gated history skips it.
    for (double rate : kRates) {
        Meter meter(rate, {1, 1});
        auto x = tone(rate, 3, {amp(-23), amp(-23)}, 2);
        x[x.size() / 2] = std::numeric_limits<float>::quiet_NaN();
        n60_measure_loudness_process_interleaved(meter.m, x.data(), 2, x.size() / 2);
        auto r = meter.read(true);
        CHECK(std::isnan(r.momentary), "%g: NaN window", rate);
        CHECK(std::isfinite(r.integrated) && std::fabs(r.integrated + 23) < 0.1, "%g: history skips NaN (%g)", rate,
              r.integrated);
        n60_measure_loudness_mark_discontinuity(meter.m, 0);
        const auto clean = tone(rate, 1, {amp(-23), amp(-23)}, 2);
        n60_measure_loudness_process_interleaved(meter.m, clean.data(), 2, clean.size() / 2);
        r = meter.read(true);
        CHECK(std::fabs(r.momentary + 23) < 0.1, "%g: recovers after a discontinuity (%g)", rate, r.momentary);
    }
}

static void testArguments() {
    n60_measure_loudness_meter *m = nullptr;
    const double w[2] = {1, -1};
    CHECK(n60_measure_loudness_create(48000, w, 2, nullptr) == N60_MEASURE_ERR_ARGUMENT, "null out");
    CHECK(n60_measure_loudness_create(48000, w, 2, &m) == N60_MEASURE_ERR_ARGUMENT && !m, "negative weight");
    CHECK(n60_measure_loudness_create(0, w, 1, &m) == N60_MEASURE_ERR_ARGUMENT, "rate 0");
    CHECK(n60_measure_loudness_create(48000, w, N60_MEASURE_LOUDNESS_MAX_CHANNELS + 1, &m) == N60_MEASURE_ERR_ARGUMENT,
          "too many channels");
    CHECK(n60_measure_loudness_create(48000, nullptr, 0, &m) == N60_MEASURE_OK && m, "no channels");
    float f = 0;
    CHECK(n60_measure_loudness_process_interleaved(m, &f, 1, 1) == N60_MEASURE_OK, "no channels process");
    n60_measure_loudness_readout r{};
    r.structSize = 4;
    CHECK(n60_measure_loudness_read(m, 0, &r) == N60_MEASURE_ERR_ARGUMENT, "short structSize");
    n60_measure_loudness_destroy(m);
    Meter two(48000, {1, 1});
    CHECK(n60_measure_loudness_process_interleaved(two.m, &f, 1, 1) == N60_MEASURE_ERR_ARGUMENT, "stride < channels");
    const float *planes[1] = {&f};
    CHECK(n60_measure_loudness_process_planar(two.m, planes, 1, 1) == N60_MEASURE_ERR_ARGUMENT, "channel count");
    n60_measure_loudness_destroy(nullptr);
}

// ---- Spectrum display ----

static void testDisplayAveraging() {
    CHECK(std::fabs(n60_measure_display_average_weight(0.05, 0.125, 7) - (1 - std::exp(-0.4))) < 1e-15, "tau weight");
    CHECK(n60_measure_display_average_weight(-1, 1, 3) == 0, "negative dt");
    CHECK(n60_measure_display_average_weight(0.05, INFINITY, 4) == 0.25, "running mean");
    const float a[3] = {0, -10, -20};
    const float b[3] = {-10, -10, -40};
    double p[3] = {};
    n60_measure_display_average(a, p, 3, 1, 1);
    CHECK(p[0] == 1 && std::fabs(p[1] - 0.1) < 1e-15, "restart");
    n60_measure_display_average(b, p, 3, 0.5, 0);
    CHECK(std::fabs(p[0] - 0.55) < 1e-15 && std::fabs(p[1] - 0.1) < 1e-15, "update");
    const double powers[3] = {1, 0, NAN};
    float db[3];
    n60_measure_display_decibels(powers, 3, -140, db);
    CHECK(db[0] == 0 && db[1] == -140 && db[2] == -140, "decibels and floor");
    CHECK(n60_measure_display_tilt_db(2000, 3) == 3.0f && n60_measure_display_tilt_db(250, 4.5) == -9.0f, "tilt");
    CHECK(n60_measure_display_tilt_db(0, 3) == 0, "tilt at 0 Hz");
}

static void testDisplayShape() {
    for (double rate : kRates) {
        // Log-spaced analyser bands, 20 Hz to Nyquist, 1/48 octave apart.
        std::vector<double> f;
        for (double v = 20; v < rate / 2; v *= std::pow(2.0, 1.0 / 48)) f.push_back(v);
        const uint32_t n = uint32_t(f.size());
        std::vector<float> flat(n, -30.0f), out(n);
        CHECK(n60_measure_display_shape(f.data(), flat.data(), n, 1.0 / 3, 0, -140, out.data()) == N60_MEASURE_OK, "shape");
        for (uint32_t i = 0; i < n; ++i) CHECK(std::fabs(out[i] + 30) < 1e-4, "%g: flat stays flat", rate);
        // A single peak spreads over about a third of an octave and keeps its power (the rows are normalised).
        std::vector<float> spike(n, -140.0f);
        const uint32_t centre = n / 2;
        spike[centre] = 0;
        n60_measure_display_shape(f.data(), spike.data(), n, 1.0 / 3, 0, -140, out.data());
        CHECK(out[centre] < -10 && out[centre] > -20, "%g: peak spread %g", rate, out[centre]);
        CHECK(out[centre + 8] > -40 && out[centre + 24] < -100, "%g: spread width", rate);
        // Off and tilt: a plain copy plus the tilt.
        n60_measure_display_shape(f.data(), flat.data(), n, 0, 3, -140, out.data());
        for (uint32_t i = 0; i < n; i += 37)
            CHECK(out[i] == -30.0f + n60_measure_display_tilt_db(f[i], 3), "%g: tilt only", rate);
        CHECK(n60_measure_display_shape(f.data(), flat.data(), n, 1.0 / 3, 0, -140, flat.data()) == N60_MEASURE_ERR_ARGUMENT,
              "aliasing with smoothing");
    }
}

// ---- E21 S15 part 3c (G103): rings, trim, drift, EBU conformance ----

static void testLoweredLimitTrimsAtOnce() {
    Meter meter(48000, {1, 1});
    for (int i = 0; i < 5000; ++i)
        n60_measure_loudness_append_synthetic(meter.m, n60_measure_loudness_to_power(-13), n60_measure_loudness_to_power(-14));
    for (int i = 0; i < 200; ++i)
        n60_measure_loudness_append_synthetic(meter.m, n60_measure_loudness_to_power(-33), n60_measure_loudness_to_power(-34));
    auto r = meter.read();
    CHECK(std::fabs(r.measuredSeconds - (5200 + 3) * 0.1) < 1e-9, "before %g", r.measuredSeconds);
    // Lowering the limit drops the 5,000 loud entries at once; the very next (cached) read already shows it.
    n60_measure_loudness_set_history_limit(meter.m, 150);
    CHECK(n60_measure_loudness_history_limit(meter.m) == 150, "limit");
    r = meter.read();
    CHECK(std::fabs(r.measuredSeconds - (150 + 3) * 0.1) < 1e-9, "trimmed at once %g", r.measuredSeconds);
    CHECK(std::fabs(r.integrated + 33) < 0.01, "histogram after the trim %g", r.integrated);
    CHECK(std::fabs(r.range) < 0.02, "range after the trim %g", r.range);
    const auto exact = meter.read(true);
    CHECK(std::fabs(exact.integrated + 33) < 1e-9 && std::fabs(exact.range) < 1e-9, "exact after the trim");
    // Clamped: 0 keeps one entry; a value above the 24 h maximum is the maximum.
    n60_measure_loudness_set_history_limit(meter.m, 0);
    CHECK(n60_measure_loudness_history_limit(meter.m) == 1 && std::fabs(meter.read().measuredSeconds - 0.4) < 1e-9, "zero");
    n60_measure_loudness_set_history_limit(meter.m, 0xffffffffu);
    CHECK(n60_measure_loudness_history_limit(meter.m) == N60_MEASURE_LOUDNESS_MAX_HISTORY, "clamped high");
}

static void testHistogramStaysExactOverManyTurnovers() {
    // Values from -69 to +29 LUFS (powers 12 decades apart) through a 997-entry ring, 400 turnovers. The histogram
    // readout must still agree with the exact gates (its sums are rebuilt per turnover, so no add/subtract residue).
    Meter meter(48000, {1, 1});
    n60_measure_loudness_set_history_limit(meter.m, 997);
    uint64_t seed = 0x9E3779B97F4A7C15ull;
    const auto next = [&seed]() {
        seed = seed * 6364136223846793005ull + 1442695040888963407ull;
        return double(seed >> 11) / double(1ull << 53);
    };
    for (int i = 0; i < 997 * 400; ++i) {
        const bool loud = (i / 3000) % 2 == 0;
        const double b = loud ? 29 - 3 * next() : -69 + 40 * next();
        const double st = loud ? 25 - 5 * next() : -60 + 30 * next();
        n60_measure_loudness_append_synthetic(meter.m, n60_measure_loudness_to_power(b), n60_measure_loudness_to_power(st));
    }
    n60_measure_loudness_set_history_limit(meter.m, 997);  // unchanged: no trim, no refresh forced
    const auto fast = meter.read();
    const auto exact = meter.read(true);
    CHECK(std::fabs(fast.integrated - exact.integrated) <= 0.01, "integrated %g vs %g", fast.integrated, exact.integrated);
    CHECK(std::fabs(fast.range - exact.range) <= 0.02, "range %g vs %g", fast.range, exact.range);
}

// Feeds sine segments to a meter, planar, in 100 ms-or-shorter chunks, with a phase-continuous 1 kHz sine
// (EBU Tech 3341/3342 use 1 kHz, case 1 above uses 997 Hz, under 0.001 dB apart; "x dBFS" is a sine of peak 10^(x / 20)). `onChunk` (may be empty) runs after each
// chunk with the frames fed so far.
struct Segment {
    double seconds;
    std::vector<double> dbfs;  // per channel; below -200 is silence
};

template <typename OnChunk>
static void feed(n60_measure_loudness_meter *m, double rate, const std::vector<Segment> &segments, OnChunk onChunk) {
    const size_t channels = segments.front().dbfs.size();
    const size_t chunk = size_t(std::lround(rate * 0.1));
    std::vector<std::vector<float>> planes(channels, std::vector<float>(chunk));
    std::vector<const float *> pointers(channels);
    for (size_t c = 0; c < channels; ++c) pointers[c] = planes[c].data();
    // One second of 1 kHz is a whole number of periods at every standard rate, so a one-second table repeats exactly.
    const uint64_t period = uint64_t(rate);
    std::vector<double> table(period);
    for (uint64_t n = 0; n < period; ++n) table[n] = std::sin(2 * kPi * 1000 * double(n) / rate);
    uint64_t frame = 0;
    for (const auto &seg : segments) {
        uint64_t left = uint64_t(std::llround(seg.seconds * rate));
        std::vector<double> a(channels);
        for (size_t c = 0; c < channels; ++c) a[c] = seg.dbfs[c] < -200 ? 0 : amp(seg.dbfs[c]);
        while (left > 0) {
            const size_t n = size_t(std::min<uint64_t>(left, chunk));
            for (size_t i = 0; i < n; ++i) {
                const double s = table[(frame + i) % period];
                for (size_t c = 0; c < channels; ++c) planes[c][i] = float(a[c] * s);
            }
            n60_measure_loudness_process_planar(m, pointers.data(), uint32_t(channels), n);
            frame += n;
            left -= n;
            onChunk(frame);
        }
    }
}

static void feed(n60_measure_loudness_meter *m, double rate, const std::vector<Segment> &segments) {
    feed(m, rate, segments, [](uint64_t) {});
}

static void testEbuTech3341() {
    struct Case {
        int number;
        std::vector<double> weights;
        std::vector<Segment> segments;
    };
    const std::vector<double> stereo = {1, 1};
    const std::vector<Case> cases = {
        {2, stereo, {{20, {-33, -33}}}},
        {3, stereo, {{10, {-36, -36}}, {60, {-23, -23}}, {10, {-36, -36}}}},
        {4, stereo, {{10, {-72, -72}}, {10, {-36, -36}}, {60, {-23, -23}}, {10, {-36, -36}}, {10, {-72, -72}}}},
        {5, stereo, {{20, {-26, -26}}, {20.1, {-20, -20}}, {20, {-26, -26}}}},
        // 5.0: L, R, C, Ls, Rs; the surrounds carry the BS.1770-4 1.41 weight.
        {6, {1, 1, 1, N60_MEASURE_LOUDNESS_SURROUND_WEIGHT, N60_MEASURE_LOUDNESS_SURROUND_WEIGHT},
         {{20, {-28, -28, -24, -30, -30}}}},
    };
    for (double rate : kRates) {
        for (const auto &c : cases) {
            Meter meter(rate, c.weights);
            feed(meter.m, rate, c.segments);
            const double expected = c.number == 2 ? -33 : -23;
            const auto q = meter.read();  // first read: from the histograms
            const auto exact = meter.read(true);
            CHECK(std::fabs(exact.integrated - expected) <= 0.1, "%g: Tech 3341 case %d I %g", rate, c.number,
                  exact.integrated);
            CHECK(std::fabs(q.integrated - expected) <= 0.1, "%g: Tech 3341 case %d histogram I %g", rate, c.number,
                  q.integrated);
            if (c.number == 2 || c.number == 6) {
                CHECK(std::fabs(exact.momentary - expected) <= 0.1 && std::fabs(exact.shortTerm - expected) <= 0.1,
                      "%g: Tech 3341 case %d M %g S %g", rate, c.number, exact.momentary, exact.shortTerm);
            }
        }
        // Constant momentary loudness: a 400 ms period, 0.18 s at -20 dBFS then 0.22 s at -30 dBFS, has the mean
        // power of -22.97 LUFS in every 400 ms window, so M holds within 0.1 LU of -23 once the first window is full.
        {
            Meter meter(rate, stereo);
            std::vector<Segment> segs;
            for (int i = 0; i < 10; ++i) {
                segs.push_back({0.18, {-20, -20}});
                segs.push_back({0.22, {-30, -30}});
            }
            double worst = 0;
            feed(meter.m, rate, segs, [&](uint64_t frames) {
                if (double(frames) < 0.4 * rate) return;
                const auto r = meter.read();
                worst = std::fmax(worst, std::fabs(r.momentary + 23));
            });
            CHECK(worst <= 0.1, "%g: constant momentary off by %g LU", rate, worst);
        }
        // Constant short-term loudness: a 3 s period, 1.34 s at -20 dBFS then 1.66 s at -30 dBFS (-22.99 LUFS mean).
        {
            Meter meter(rate, stereo);
            std::vector<Segment> segs;
            for (int i = 0; i < 4; ++i) {
                segs.push_back({1.34, {-20, -20}});
                segs.push_back({1.66, {-30, -30}});
            }
            double worst = 0;
            feed(meter.m, rate, segs, [&](uint64_t frames) {
                if (double(frames) < 3.0 * rate) return;
                const auto r = meter.read();
                worst = std::fmax(worst, std::fabs(r.shortTerm + 23));
            });
            CHECK(worst <= 0.1, "%g: constant short-term off by %g LU", rate, worst);
        }
    }
}

static void testEbuTech3342() {
    struct Case {
        int number;
        double expected;
        std::vector<double> levels;  // 20 s each, stereo
    };
    const Case cases[] = {
        {1, 10, {-20, -30}},
        {2, 5, {-20, -15}},
        {3, 20, {-40, -20}},
        {4, 15, {-50, -35, -20, -35, -50}},
    };
    for (double rate : kRates) {
        for (const auto &c : cases) {
            std::vector<Segment> segs;
            for (double level : c.levels) segs.push_back({20, {level, level}});
            Meter meter(rate, {1, 1});
            feed(meter.m, rate, segs);
            const auto q = meter.read();
            const auto exact = meter.read(true);
            CHECK(std::fabs(exact.range - c.expected) <= 1, "%g: Tech 3342 case %d LRA %g", rate, c.number, exact.range);
            CHECK(std::fabs(q.range - c.expected) <= 1, "%g: Tech 3342 case %d histogram LRA %g", rate, c.number, q.range);
        }
    }
}

int main() {
    testArguments();
    testKWeighting();
    testWeightsAndConversions();
    testToneAtEveryRate();
    testPlanarMatchesInterleavedAndWeights();
    testDeterministicAcrossChunks();
    testGating();
    testHistoryTrimDiscontinuityAndReset();
    testNaNInput();
    testLoweredLimitTrimsAtOnce();
    testHistogramStaysExactOverManyTurnovers();
    testEbuTech3341();
    testEbuTech3342();
    testDisplayAveraging();
    testDisplayShape();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("measure loudness: ok\n");
    return 0;
}
