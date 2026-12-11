// E21 S15 part 3g (G107): the routing editor, boost guard, alignment and headphone responses and the headphone PEQ fit,
// moved from the shell. Every rate-dependent case runs at the eight standard rates against an independent std::complex
// evaluation.
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/biquad.h"
#include "n60/graph.h"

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

using C = std::complex<double>;
static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static std::vector<double> logGrid(double lo, double hi, int n) {
    std::vector<double> f(n);
    for (int i = 0; i < n; ++i) f[i] = lo * std::pow(hi / lo, double(i) / (n - 1));
    return f;
}

static C section(const double *c, double hz, double rate) {
    const C z1 = std::polar(1.0, -2 * kPi * hz / rate);
    return (c[0] + c[1] * z1 + c[2] * z1 * z1) / (1.0 + c[3] * z1 + c[4] * z1 * z1);
}

static void testBands() {
    const n60_eq_band_spec bands[] = {{N60BiquadFilterTypePeaking, 0, 1000, 6, 1.4},
                                      {N60BiquadFilterTypeLowShelf, 0, 120, -4, 0.7},
                                      {N60BiquadFilterTypeHighShelf, N60_EQ_BAND_SKIP, 8000, 9, 0.7},
                                      {N60BiquadFilterTypePeakingConstantQ, 0, 3000, -8, 3}};
    for (double rate : kRates) {
        const auto f = logGrid(20, std::fmin(20000, 0.45 * rate), 97);
        std::vector<double> re(f.size()), im(f.size()), db(f.size());
        CHECK(n60_eq_bands_response(bands, 4, rate, 0, f.data(), uint32_t(f.size()), re.data(), im.data(), db.data()) == 1,
              "bands %g", rate);
        double c[4][5];
        for (int b = 0; b < 4; ++b)
            CHECK(n60_eq_design_section(bands[b].type, rate, bands[b].frequencyHz, bands[b].gainDb, bands[b].q, c[b]) == 1,
                  "design");
        double worst = 0, worstDb = 0;
        for (size_t i = 0; i < f.size(); ++i) {
            C h = section(c[0], f[i], rate) * section(c[1], f[i], rate) * section(c[3], f[i], rate);
            worst = std::fmax(worst, std::abs(h - C(re[i], im[i])));
            worstDb = std::fmax(worstDb, std::fabs(20 * std::log10(std::abs(h)) - db[i]));
        }
        CHECK(worst < 1e-9 && worstDb < 1e-9, "bands vs reference at %g: %g %g", rate, worst, worstDb);
        // Float rounding stays near double (a 120 Hz shelf at 384 kHz sits close to z = 1, so the bound widens).
        std::vector<double> dbFloat(f.size());
        CHECK(n60_eq_bands_response(bands, 4, rate, N60_EQ_BANDS_FLOAT | N60_EQ_BANDS_STRICT, f.data(),
                                    uint32_t(f.size()), nullptr, nullptr, dbFloat.data()) == 1,
              "float strict %g", rate);
        double drift = 0;
        for (size_t i = 0; i < f.size(); ++i) drift = std::fmax(drift, std::fabs(dbFloat[i] - db[i]));
        CHECK(drift < (rate <= 96000 ? 0.05 : 0.3), "float drift %g at %g", drift, rate);
        // STRICT refuses a frequency at Nyquist; non-strict reads it.
        const double nyq = rate / 2;
        CHECK(n60_eq_bands_response(bands, 1, rate, N60_EQ_BANDS_STRICT, &nyq, 1, nullptr, nullptr, dbFloat.data()) == 0,
              "strict nyquist");
    }
    // A refused design: unity when not strict, failure when strict.
    const n60_eq_band_spec bad = {N60BiquadFilterTypePeaking, 0, 1000, 60, 1};
    const double hz = 1000;
    double db = 99;
    CHECK(n60_eq_bands_response(&bad, 1, 48000, 0, &hz, 1, nullptr, nullptr, &db) == 1 && db == 0, "refused unity");
    CHECK(n60_eq_bands_response(&bad, 1, 48000, N60_EQ_BANDS_STRICT, &hz, 1, nullptr, nullptr, &db) == 0, "refused strict");
    CHECK(n60_eq_bands_response(nullptr, 1, 48000, 0, &hz, 1, nullptr, nullptr, &db) == 0, "null bands");
    CHECK(n60_eq_bands_response(&bad, 1, 0, 0, &hz, 1, nullptr, nullptr, &db) == 0, "zero rate");
}

// The analog Linkwitz transform at the pre-warped frequency equals its bilinear digital design exactly.
static void testLinkwitz() {
    for (double rate : kRates) {
        const double f0 = 45, q0 = 0.6, fp = 25, qp = 0.5;
        const double k = 2 * rate;
        const double w0 = k * std::tan(kPi * f0 / rate), wp = k * std::tan(kPi * fp / rate);
        const double nb[3] = {k * k + (w0 / q0) * k + w0 * w0, 2 * (w0 * w0 - k * k), k * k - (w0 / q0) * k + w0 * w0};
        const double da[3] = {k * k + (wp / qp) * k + wp * wp, 2 * (wp * wp - k * k), k * k - (wp / qp) * k + wp * wp};
        const auto f = logGrid(10, std::fmin(20000, 0.45 * rate), 61);
        std::vector<double> re(f.size()), im(f.size()), db(f.size());
        CHECK(n60_eq_linkwitz_response(rate, f0, q0, fp, qp, f.data(), uint32_t(f.size()), re.data(), im.data(),
                                       db.data()) == 1,
              "linkwitz %g", rate);
        double worst = 0;
        for (size_t i = 0; i < f.size(); ++i) {
            const C z1 = std::polar(1.0, -2 * kPi * f[i] / rate);
            const C h = (nb[0] + nb[1] * z1 + nb[2] * z1 * z1) / (da[0] + da[1] * z1 + da[2] * z1 * z1);
            worst = std::fmax(worst, std::abs(h - C(re[i], im[i])) / std::abs(h));
            CHECK(std::fabs(db[i] - 20 * std::log10(std::abs(h))) < 1e-6, "linkwitz db");
        }
        CHECK(worst < 1e-6, "linkwitz vs bilinear at %g: %g", rate, worst);
        // Far above both corners the transform is unity; at DC it tends to (f0 / fp)^2.
        CHECK(std::fabs(db.back()) < 0.01, "linkwitz top %g", db.back());
    }
    const double hz = 100;
    double db;
    CHECK(n60_eq_linkwitz_response(48000, 30000, 0.7, 20, 0.5, &hz, 1, nullptr, nullptr, &db) == 0, "f0 above nyquist");
    CHECK(n60_eq_linkwitz_response(48000, 40, 0, 20, 0.5, &hz, 1, nullptr, nullptr, &db) == 0, "zero q");
}

static void testFirAndWays() {
    for (double rate : kRates) {
        std::vector<float> taps(257, 0.0f);
        taps[100] = 1.0f;
        taps[101] = 0.5f;
        taps[40] = -0.25f;
        CHECK(n60_eq_fir_peak_index(taps.data(), 257) == 100, "peak index");
        const auto f = logGrid(20, std::fmin(20000, 0.45 * rate), 41);
        std::vector<double> re(f.size()), im(f.size());
        CHECK(n60_eq_fir_delayed_response(taps.data(), 257, rate, 100, f.data(), uint32_t(f.size()), re.data(),
                                          im.data()) == 1,
              "fir");
        double worst = 0;
        for (size_t i = 0; i < f.size(); ++i) {
            C h = 0;
            for (int k = 0; k < 257; ++k) h += double(taps[k]) * std::polar(1.0, -2 * kPi * f[i] * k / rate);
            h *= std::polar(1.0, 2 * kPi * f[i] * 100 / rate);
            worst = std::fmax(worst, std::abs(h - C(re[i], im[i])));
        }
        CHECK(worst < 1e-9, "fir vs dft at %g: %g", rate, worst);

        // Two ways: a second-order Butterworth HP and LP at 2 kHz (bilinear), LP inverted, sum is flat (LR2-like
        // in-phase allpass for Butterworth Q 0.5 pair). Check against a std::complex sum, including bands, FIR and trim.
        const double fc = 2000, k = 2 * rate, wc = k * std::tan(kPi * fc / rate), q = 0.5;
        const double a0 = k * k + (wc / q) * k + wc * wc;
        const double lp[5] = {wc * wc / a0, 2 * wc * wc / a0, wc * wc / a0, 2 * (wc * wc - k * k) / a0,
                              (k * k - (wc / q) * k + wc * wc) / a0};
        const double hp[5] = {k * k / a0, -2 * k * k / a0, k * k / a0, lp[3], lp[4]};
        const n60_eq_band_spec band = {N60BiquadFilterTypePeaking, 0, 500, -3, 2};
        n60_eq_way_spec ways[2] = {};
        ways[0].structSize = ways[1].structSize = sizeof(n60_eq_way_spec);
        ways[0].filterSections = lp;
        ways[0].filterSectionCount = 1;
        ways[0].bands = &band;
        ways[0].bandCount = 1;
        ways[0].flags = N60_EQ_WAY_INVERT | N60_EQ_WAY_LINKWITZ;
        ways[0].linkwitz[0] = 45;
        ways[0].linkwitz[1] = 0.6;
        ways[0].linkwitz[2] = 25;
        ways[0].linkwitz[3] = 0.5;
        ways[1].filterSections = hp;
        ways[1].filterSectionCount = 1;
        ways[1].firRe = re.data();
        ways[1].firIm = im.data();
        ways[1].gainDb = -2;
        std::vector<double> sre(f.size()), sim(f.size()), lre(f.size()), lim(f.size());
        CHECK(n60_eq_ways_response(ways, 2, rate, f.data(), uint32_t(f.size()), sre.data(), sim.data()) == 1, "ways");
        n60_eq_linkwitz_response(rate, 45, 0.6, 25, 0.5, f.data(), uint32_t(f.size()), lre.data(), lim.data(), nullptr);
        double bc[5];
        n60_eq_design_section(band.type, rate, band.frequencyHz, band.gainDb, band.q, bc);
        double worstSum = 0;
        for (size_t i = 0; i < f.size(); ++i) {
            const C a = -section(lp, f[i], rate) * section(bc, f[i], rate) * C(lre[i], lim[i]);
            const C b = section(hp, f[i], rate) * C(re[i], im[i]) * std::pow(10.0, -2.0 / 20);
            worstSum = std::fmax(worstSum, std::abs(a + b - C(sre[i], sim[i])));
        }
        CHECK(worstSum < 1e-9, "ways vs reference at %g: %g", rate, worstSum);
        // Zero phase: the filters contribute their magnitude only.
        n60_eq_way_spec zp = {};
        zp.structSize = sizeof zp;
        zp.flags = N60_EQ_WAY_FILTERS_ZERO_PHASE;
        zp.filterSections = lp;
        zp.filterSectionCount = 1;
        CHECK(n60_eq_ways_response(&zp, 1, rate, f.data(), uint32_t(f.size()), sre.data(), sim.data()) == 1, "zp");
        for (size_t i = 0; i < f.size(); ++i)
            CHECK(sim[i] == 0 && std::fabs(sre[i] - std::abs(section(lp, f[i], rate))) < 1e-12, "zero phase");
        std::vector<double> db(f.size());
        CHECK(n60_eq_complex_db(sre.data(), sim.data(), uint32_t(f.size()), 1e-12, db.data()) == 1, "complex db");
        CHECK(std::fabs(db[0] - 20 * std::log10(sre[0])) < 1e-12, "complex db value");
    }
    n60_eq_way_spec shortWay = {};
    shortWay.structSize = 8;
    double re, im;
    const double hz = 100;
    CHECK(n60_eq_ways_response(&shortWay, 1, 48000, &hz, 1, &re, &im) == 0, "short struct");
}

static void testGridAndLevelFit() {
    const double grid[] = {20, 50, 100, 200, 400, 800};
    const double a[] = {1, 5, 3, 5, 9, -1};
    const double b[] = {0, 0, 0, 0, -10, 0};
    double peak = 0;
    CHECK(n60_eq_grid_peak(grid, a, nullptr, 6, 50, 400, 1, &peak) == 4 && peak == 9, "inclusive peak");
    CHECK(n60_eq_grid_peak(grid, a, nullptr, 6, 50, 400, 0, &peak) == 1 && peak == 5, "first of ties, exclusive top");
    CHECK(n60_eq_grid_peak(grid, a, b, 6, 50, 400, 1, &peak) == 1, "with b");
    CHECK(n60_eq_grid_peak(grid, a, nullptr, 6, 900, 1000, 1, &peak) == -1, "empty range");
    const double curve[] = {0, 1, 2, 3, 4, 5};
    const double ref[] = {-300, 4, 4, 7, 6, 0};
    double shifted[6], dev = -1;
    CHECK(n60_eq_level_fit_curve(curve, ref, grid, 6, 50, 400, -200, shifted, &dev) == 1, "level fit");
    // offset = mean(3, 2, 4, 2) = 2.75; deviations |4-3.75|, |4-4.75|, |7-5.75|, |6-6.75| -> 1.25.
    CHECK(std::fabs(shifted[0] - 2.75) < 1e-12 && std::fabs(dev - 1.25) < 1e-12, "level fit values %g %g", shifted[0], dev);
    CHECK(n60_eq_level_fit_curve(curve, ref, grid, 6, 5000, 6000, -200, shifted, &dev) == 1 && dev == 0 &&
              shifted[3] == 3,
          "no points");
}

static n60_eq_fit_options autoOptions() {
    n60_eq_fit_options o = {};
    o.structSize = sizeof o;
    o.flags = N60_EQ_FIT_ALIGN_TARGET | N60_EQ_FIT_SHELVES | N60_EQ_FIT_FLOAT;
    o.maxBands = 8;
    o.refinementSweeps = 3;
    o.fitUpperHz = 20000;
    o.candidateTopHz = 20000;
    o.improvementDb = 0.02;
    o.minGainDb = -12;
    o.maxBoostDb = 6;
    o.maxBoostHighDb = 3;
    o.highBoostAboveHz = 10000;
    return o;
}

static void testFit() {
    for (double rate : kRates) {
        // A response made of two known bands and a level offset: the fit must nearly remove them.
        std::vector<double> f;
        for (double hz = 20; hz <= std::fmin(20000, 0.45 * rate); hz *= std::pow(2.0, 1.0 / 24)) f.push_back(hz);
        const uint32_t n = uint32_t(f.size());
        const n60_eq_band_spec made[] = {{N60BiquadFilterTypePeaking, 0, 2500, 5, 2}, {N60BiquadFilterTypeLowShelf, 0, 105, -4, 0.7}};
        std::vector<double> response(n), target(n, 0);
        n60_eq_bands_response(made, 2, rate, 0, f.data(), n, nullptr, nullptr, response.data());
        for (auto &r : response) r += 3;
        n60_eq_fit_result result = {};
        result.structSize = sizeof result;
        const n60_eq_fit_options o = autoOptions();
        CHECK(n60_eq_fit_peq(f.data(), response.data(), target.data(), n, rate, &o, &result) == 1, "fit %g", rate);
        CHECK(result.bandCount >= 1 && result.bandCount <= 8, "band count %u", result.bandCount);
        CHECK(result.rmseBeforeDb > 1 && result.rmseAfterDb < 0.4 * result.rmseBeforeDb,
              "fit improves at %g: %g -> %g", rate, result.rmseBeforeDb, result.rmseAfterDb);
        // The reported RMSE is the RMSE of the corrected response.
        std::vector<double> eq(n);
        CHECK(n60_eq_bands_response(result.bands, result.bandCount, rate, N60_EQ_BANDS_FLOAT, f.data(), n, nullptr,
                                    nullptr, eq.data()) == 1,
              "eval");
        double offset = 0;
        int used = 0;
        for (uint32_t i = 0; i < n; ++i)
            if (f[i] >= 250 && f[i] <= 2500) {
                offset += response[i] - target[i];
                ++used;
            }
        offset /= used;
        double sum = 0;
        for (uint32_t i = 0; i < n; ++i) {
            const double r = target[i] + offset - response[i] - eq[i];
            sum += r * r;
        }
        CHECK(std::fabs(std::sqrt(sum / n) - result.rmseAfterDb) < 1e-9, "rmse matches");
        for (uint32_t b = 0; b < result.bandCount; ++b) {
            const auto &band = result.bands[b];
            const double limit = (band.type == N60BiquadFilterTypeHighShelf || band.frequencyHz > 10000) ? 3 : 6;
            CHECK(band.gainDb >= -12 && band.gainDb <= limit && band.frequencyHz >= 20 && band.frequencyHz < 20000,
                  "band limits");
        }
        // Deterministic.
        n60_eq_fit_result again = {};
        again.structSize = sizeof again;
        n60_eq_fit_peq(f.data(), response.data(), target.data(), n, rate, &o, &again);
        CHECK(again.bandCount == result.bandCount && again.rmseAfterDb == result.rmseAfterDb, "deterministic");
        // Research designer form: peaking only, greedy, no alignment; a flat response needs nothing.
        n60_eq_fit_options r = autoOptions();
        r.flags = N60_EQ_FIT_FLOAT;
        r.refinementSweeps = 0;
        r.improvementDb = 0.035;
        r.maxBoostHighDb = 6;
        std::vector<double> flat(n, 0);
        CHECK(n60_eq_fit_peq(f.data(), flat.data(), target.data(), n, rate, &r, &result) == 1 && result.bandCount == 0 &&
                  result.rmseAfterDb == 0,
              "flat needs no band");
    }
    n60_eq_fit_options o = autoOptions();
    n60_eq_fit_result result = {};
    result.structSize = sizeof result;
    const double f = 100, v = 0;
    o.maxBands = 17;
    CHECK(n60_eq_fit_peq(&f, &v, &v, 1, 48000, &o, &result) == 0, "too many bands");
    o.maxBands = 4;
    result.structSize = 4;
    CHECK(n60_eq_fit_peq(&f, &v, &v, 1, 48000, &o, &result) == 0, "short result");
    result.structSize = sizeof result;
    const double bad = NAN;
    CHECK(n60_eq_fit_peq(&f, &bad, &v, 1, 48000, &o, &result) == 0, "nan response");
    CHECK(n60_eq_fit_peq(&f, &v, &bad, 1, 48000, &o, &result) == 0, "nan target");
    CHECK(n60_eq_fit_peq(&bad, &v, &v, 1, 48000, &o, &result) == 0, "nan frequency");
    n60_eq_fit_options n = o;
    n.fitUpperHz = NAN;
    CHECK(n60_eq_fit_peq(&f, &v, &v, 1, 48000, &n, &result) == 0, "nan option");
    n = o;
    n.maxBoostDb = INFINITY;
    CHECK(n60_eq_fit_peq(&f, &v, &v, 1, 48000, &n, &result) == 0, "inf gain limit");
    n = o;
    n.refinementSweeps = N60_EQ_FIT_MAX_SWEEPS + 1;
    CHECK(n60_eq_fit_peq(&f, &v, &v, 1, 48000, &n, &result) == 0, "too many sweeps");
    n = o;
    n.fitUpperHz = INFINITY;
    CHECK(n60_eq_fit_peq(&f, &v, &v, 1, 48000, &n, &result) == 1, "inf upper limit allowed");
    // Invalid inputs to the response helpers.
    const n60_eq_band_spec peak = {N60BiquadFilterTypePeaking, 0, 1000, 3, 1};
    double re, im, db;
    CHECK(n60_eq_bands_response(&peak, 1, NAN, 0, &f, 1, &re, &im, &db) == 0, "nan rate");
    const n60_eq_band_spec nanBand = {N60BiquadFilterTypePeaking, 0, 1000, NAN, 1};
    CHECK(n60_eq_bands_response(&nanBand, 1, 48000, N60_EQ_BANDS_STRICT, &f, 1, &re, &im, &db) == 0, "nan gain strict");
    CHECK(n60_eq_bands_response(&peak, 1, 48000, N60_EQ_BANDS_STRICT, &bad, 1, &re, &im, &db) == 0, "nan hz strict");
    const double one = 1, zero = 0;
    CHECK(n60_eq_complex_db(&one, &zero, 1, 0, &db) == 0 && n60_eq_complex_db(&one, &zero, 1, NAN, &db) == 0, "floor");
    const float tap = 1;
    CHECK(n60_eq_fir_delayed_response(&tap, 1, 48000, NAN, &f, 1, &re, &im) == 0, "nan delay");
    const double grid[] = {100, 200, 300}, a[] = {NAN, 1, 2};
    double peakValue = 0;
    CHECK(n60_eq_grid_peak(grid, a, nullptr, 3, 0, 1000, 1, &peakValue) == 2 && peakValue == 2, "nan skipped in peak");
}

int main() {
    testBands();
    testLinkwitz();
    testFirAndWays();
    testGridAndLevelFit();
    testFit();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("eq routing response: ok\n");
    return 0;
}
