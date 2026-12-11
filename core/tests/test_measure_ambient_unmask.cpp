// E21 S15 part 3f (G105): ambient-compensation and conversation-unmasking maths, moved from the shell's
// AmbientCompensation, AmbientUnmaskOverlay, ConversationUnmasking and ConversationUnmaskingInputs files.
// Rate-dependent cases run at the eight standard rates.
#include <cmath>
#include <cstdint>
#include <cstdio>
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
static const unsigned kBands = N60_MEASURE_SII_BANDS;

static void testBands() {
    double c[kBands], w[kBands];
    n60_measure_sii_centres(c);
    n60_measure_sii_importance(w);
    CHECK(c[0] == 200 && c[7] == 1000 && c[16] == 8000, "centres");
    double sum = 0;
    for (unsigned i = 0; i < kBands; ++i) {
        CHECK(w[i] > 0, "importance %u positive", i);
        sum += w[i];
    }
    CHECK(std::fabs(sum - 1) < 1e-12, "importance sums to 1 (%g)", sum);
    CHECK(n60_measure_sii_audibility(-15) == 0 && n60_measure_sii_audibility(15) == 1, "audibility ends");
    CHECK(n60_measure_sii_audibility(0) == 0.5 && n60_measure_sii_audibility(-40) == 0, "audibility mid and clamp");
    double speech[kBands], music[kBands], cuts[kBands] = {}, noise[kBands];
    for (unsigned i = 0; i < kBands; ++i) {
        speech[i] = 60;
        music[i] = 60;
        noise[i] = 60;
    }
    CHECK(std::fabs(n60_measure_sii(speech, music, cuts, nullptr) - 0.5) < 1e-12, "equal levels give 0.5");
    // Equal noise adds 3.01 dB to the masker: audibility (15 - 3.0103) / 30 in every band.
    const double expected = (15 - 10 * std::log10(2.0)) / 30;
    CHECK(std::fabs(n60_measure_sii(speech, music, cuts, noise) - expected) < 1e-12, "noise adds to the masker");
    for (unsigned i = 0; i < kBands; ++i) cuts[i] = 20;
    CHECK(std::fabs(n60_measure_sii(speech, music, cuts, nullptr) - 1) < 1e-12, "20 dB cuts unmask fully");
}

static n60_measure_unmask_config config() {
    n60_measure_unmask_config c{};
    c.struct_size = sizeof c;
    c.max_band_cut_db = 4;
    c.max_overall_cut_db = 2;
    c.untouched_below_hz = 250;
    c.step_db = 0.5;
    c.min_speech_confidence = 0.4;
    c.min_music_masker_share = 0.5;
    return c;
}

static void testPlan() {
    double speech[kBands], music[kBands], centres[kBands];
    n60_measure_sii_centres(centres);
    for (unsigned i = 0; i < kBands; ++i) {
        speech[i] = 55;
        music[i] = 60;
    }
    n60_measure_unmask_config c = config();
    n60_measure_unmask_plan_result r{};
    r.struct_size = sizeof r;
    CHECK(n60_measure_unmask_plan(&c, speech, music, 70, 1, nullptr, &r) == N60_MEASURE_OK, "plan");
    CHECK(r.sii_after > r.sii_before, "plan helps (%g -> %g)", r.sii_before, r.sii_after);
    CHECK(r.overall_change_db >= -c.max_overall_cut_db - 1e-9 && r.overall_change_db < 0, "overall %g", r.overall_change_db);
    double total = 0;
    for (unsigned i = 0; i < kBands; ++i) {
        CHECK(r.cuts_db[i] >= 0 && r.cuts_db[i] <= c.max_band_cut_db + 1e-9, "cut %u in range", i);
        CHECK(std::fabs(std::remainder(r.cuts_db[i], c.step_db)) < 1e-9, "cut %u on the step grid", i);
        if (centres[i] < c.untouched_below_hz) CHECK(r.cuts_db[i] == 0, "band %u below the floor untouched", i);
        total += r.cuts_db[i];
    }
    CHECK(total > 0, "something cut");
    CHECK(std::fabs(n60_measure_unmask_overall_db(music, 70, r.cuts_db) - r.overall_change_db) < 1e-12, "overall agrees");
    n60_measure_unmask_plan_result quiet{};
    quiet.struct_size = sizeof quiet;
    CHECK(n60_measure_unmask_plan(&c, speech, music, 70, 0.1, nullptr, &quiet) == N60_MEASURE_OK, "low confidence");
    for (unsigned i = 0; i < kBands; ++i) CHECK(quiet.cuts_db[i] == 0, "low confidence cuts nothing");
    CHECK(quiet.sii_after == quiet.sii_before && quiet.overall_change_db == 0, "low confidence unchanged");
    // Noise far above the music: the music is not the masker, so nothing is cut.
    double noise[kBands];
    for (unsigned i = 0; i < kBands; ++i) noise[i] = 80;
    CHECK(n60_measure_unmask_plan(&c, speech, music, 70, 1, noise, &quiet) == N60_MEASURE_OK, "noisy");
    for (unsigned i = 0; i < kBands; ++i) CHECK(quiet.cuts_db[i] == 0, "noise-masked band %u not cut", i);
    c.step_db = 0;
    CHECK(n60_measure_unmask_plan(&c, speech, music, 70, 1, nullptr, &r) == N60_MEASURE_ERR_ARGUMENT, "zero step");
    c = config();
    speech[3] = NAN;
    CHECK(n60_measure_unmask_plan(&c, speech, music, 70, 1, nullptr, &r) == N60_MEASURE_ERR_ARGUMENT, "NaN speech");
    r.struct_size = 0;
    speech[3] = 55;
    CHECK(n60_measure_unmask_plan(&c, speech, music, 70, 1, nullptr, &r) == N60_MEASURE_ERR_ARGUMENT, "struct_size");

    const double previous[3] = {0, 3, 2}, target[3] = {4, 0, 2.2};
    double limited[3];
    n60_measure_unmask_rate_limit(previous, target, 3, 1, 0.5, limited);
    CHECK(limited[0] == 1 && limited[1] == 2.5 && std::fabs(limited[2] - 2.2) < 1e-15, "rate limit");
}

static void testEnvelopeAndConfidence() {
    for (double rate : kRates) {
        std::vector<float> x(static_cast<size_t>(rate));
        for (size_t i = 0; i < x.size(); ++i) x[i] = (i % 2) ? 0.25f : -0.25f;
        const uint64_t blocks = n60_measure_speech_envelope(x.data(), x.size(), rate, 100, nullptr, 0);
        CHECK(blocks == 100, "100 blocks a second at %g (%llu)", rate, static_cast<unsigned long long>(blocks));
        std::vector<double> env(blocks);
        n60_measure_speech_envelope(x.data(), x.size(), rate, 100, env.data(), env.size());
        for (double v : env) CHECK(std::fabs(v - 0.25) < 1e-12, "envelope RMS at %g", rate);
    }
    const double envRate = 100;
    std::vector<double> syllables(400), flat(400, 1), fast(400);
    for (size_t n = 0; n < syllables.size(); ++n) {
        syllables[n] = 1 + 0.9 * std::sin(2 * kPi * 4 * static_cast<double>(n) / envRate);
        fast[n] = 1 + 0.9 * std::sin(2 * kPi * 20 * static_cast<double>(n) / envRate);
    }
    const double speechLike = n60_measure_speech_confidence(syllables.data(), syllables.size(), envRate);
    CHECK(speechLike > 0.9, "4 Hz modulation reads as speech (%g)", speechLike);
    CHECK(n60_measure_speech_confidence(flat.data(), flat.size(), envRate) == 0, "flat envelope is not speech");
    CHECK(n60_measure_speech_confidence(fast.data(), fast.size(), envRate) < 0.1, "20 Hz modulation is not speech");
    CHECK(n60_measure_speech_confidence(syllables.data(), 150, envRate) == 0, "under two seconds");
}

static void testAggregate() {
    const double half = std::pow(2.0, 1.0 / 6.0);
    // 1/48-octave bands of equal level from 100 Hz to 16 kHz: constant power per log-frequency, so each SII band
    // receives that density times its own log width, and the outside power is the rest.
    std::vector<double> lower, upper, level;
    const double step = std::pow(2.0, 1.0 / 48.0);
    for (double f = 100; f * step <= 16000 * 1.0000001; f *= step) {
        lower.push_back(f);
        upper.push_back(f * step);
        level.push_back(30);
    }
    double out[kBands], outside = 0;
    CHECK(n60_measure_sii_aggregate(lower.data(), upper.data(), level.data(), lower.size(), out, &outside) ==
              N60_MEASURE_OK,
          "aggregate");
    const double density = 1000 / std::log(step);
    double inside = 0;
    for (unsigned i = 0; i < kBands; ++i) {
        const double expected = 10 * std::log10(density * std::log(half * half));
        CHECK(std::fabs(out[i] - expected) < 1e-9, "band %u level %g, expected %g", i, out[i], expected);
        inside += density * std::log(half * half);
    }
    const double total = 1000.0 * static_cast<double>(lower.size());
    CHECK(std::fabs(outside - 10 * std::log10(total - inside)) < 1e-6, "outside power %g", outside);
    // Remove the input bands around 1 kHz: that SII band loses its coverage.
    for (size_t k = 0; k < lower.size();) {
        if (upper[k] > 950 && lower[k] < 1050) {
            lower.erase(lower.begin() + static_cast<long>(k));
            upper.erase(upper.begin() + static_cast<long>(k));
            level.erase(level.begin() + static_cast<long>(k));
        } else {
            ++k;
        }
    }
    CHECK(n60_measure_sii_aggregate(lower.data(), upper.data(), level.data(), lower.size(), out, &outside) ==
              N60_MEASURE_ERR_SIZE,
          "a missing band fails coverage");
    level[2] = NAN;
    CHECK(n60_measure_sii_aggregate(lower.data(), upper.data(), level.data(), lower.size(), out, &outside) ==
              N60_MEASURE_ERR_ARGUMENT,
          "NaN level");

    double residual[kBands], baseline[kBands], speech[kBands];
    for (unsigned i = 0; i < kBands; ++i) {
        residual[i] = i < 8 ? 10 * std::log10(2.0) : 0;
        baseline[i] = 0;
    }
    n60_measure_unmask_speech_levels(residual, baseline, 20, speech);
    CHECK(std::fabs(speech[0]) < 1e-9, "residual twice the baseline leaves the baseline power (%g)", speech[0]);
    CHECK(std::fabs(speech[10] + 20) < 1e-9, "no excess sits on the floor (%g)", speech[10]);
}

static void testOverlay() {
    for (double rate : kRates) {
        const double q = n60_measure_unmask_section_q();
        CHECK(std::fabs(q - 4.318473) < 1e-5, "third-octave Q %g", q);
        // RBJ peaking: the gain at the centre is exact.
        CHECK(std::fabs(n60_measure_unmask_peaking_db(1000, -4, 1000, rate) + 4) < 1e-9, "peak gain at %g", rate);
        CHECK(n60_measure_unmask_peaking_db(rate, -4, 1000, rate) == 0, "centre above Nyquist is flat");
        double cuts[kBands] = {}, gains[kBands];
        for (unsigned i = 8; i <= 11; ++i) cuts[i] = 3;
        CHECK(n60_measure_unmask_section_gains(cuts, rate, gains) == N60_MEASURE_OK, "gains at %g", rate);
        double centres[kBands];
        n60_measure_sii_centres(centres);
        for (unsigned i = 0; i < kBands; ++i) {
            CHECK(gains[i] <= 0 && gains[i] >= N60_MEASURE_UNMASK_MIN_SECTION_GAIN_DB, "gain %u range at %g", i, rate);
            const double at = n60_measure_unmask_response_db(gains, centres[i], rate);
            CHECK(std::fabs(at + cuts[i]) < 1.0, "band %u realised %g for %g at %g", i, at, cuts[i], rate);
        }
        CHECK(n60_measure_unmask_minimum_response_db(gains, rate) >= -N60_MEASURE_UNMASK_MAX_REALISED_CUT_DB - 1e-9,
              "realised cut limit at %g", rate);
        for (unsigned i = 0; i < kBands; ++i) cuts[i] = N60_MEASURE_UNMASK_MAX_PLANNED_CUT_DB;
        CHECK(n60_measure_unmask_section_gains(cuts, rate, gains) == N60_MEASURE_OK, "full plan at %g", rate);
        const double worst = n60_measure_unmask_minimum_response_db(gains, rate);
        CHECK(worst >= -N60_MEASURE_UNMASK_MAX_REALISED_CUT_DB - 1e-9 && worst < -5, "scaled to the limit (%g) at %g",
              worst, rate);
        cuts[0] = N60_MEASURE_UNMASK_MAX_PLANNED_CUT_DB + 0.5;
        CHECK(n60_measure_unmask_section_gains(cuts, rate, gains) == N60_MEASURE_ERR_ARGUMENT, "invalid plan at %g", rate);
    }
}

static void testAmbientHelpers() {
    double f[5];
    n60_measure_log_spaced(20, 20000, 5, f);
    CHECK(std::fabs(f[0] - 20) < 1e-12 && std::fabs(f[4] - 20000) < 1e-9, "log-spaced ends");
    CHECK(std::fabs(f[2] - std::sqrt(20.0 * 20000)) < 1e-9, "log-spaced middle");
    const double centre[4] = {100, 1000, 3000, NAN}, level[4] = {0, 0, 0, 0};
    CHECK(std::fabs(n60_measure_band_energy_fraction(centre, level, 4, 500, 4000, 20, 20000) - 2.0 / 3.0) < 1e-12,
          "energy fraction");
    CHECK(n60_measure_band_energy_fraction(centre, level, 4, 500, 4000, 30000, 40000) == 0, "empty denominator");
    CHECK(n60_measure_ambient_smooth(1, 5, 0, 1, 1) == 1, "no time, no change");
    const double rise = n60_measure_ambient_smooth(0, 4, 1, 1, 10);
    CHECK(std::fabs(rise - 4 * (1 - std::exp(-1.0))) < 1e-12, "rise time constant");
    const double fall = n60_measure_ambient_smooth(4, 0, 1, 1, 10);
    CHECK(std::fabs(fall - (4 - 4 * (1 - std::exp(-0.1)))) < 1e-12, "fall time constant");
}

int main() {
    testBands();
    testPlan();
    testEnvelopeAndConfidence();
    testAggregate();
    testOverlay();
    testAmbientHelpers();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core_measure_ambient_unmask: ok\n");
    return 0;
}
