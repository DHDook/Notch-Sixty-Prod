// E21 S15 part 3e (G104, G109): behavioural harness for the Quiet Zone tonal maths (n60/anc_design.h v3) and the speaker
// driver bus scalars (n60/speaker_driver_processing.h) through the C ABI at the eight standard rates. References are closed
// forms written here (known tones, known delays, known gains). Bit-exact parity with the old Swift is the XCTest
// QuietZoneMathsCoreParityTests. Nothing here produces audio or touches a live ANC path.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/anc_design.h"
#include "n60/speaker_driver_processing.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static n60_anc_complex polar(double magnitude, double phase) {
    return n60_anc_complex{magnitude * std::cos(phase), magnitude * std::sin(phase)};
}

static std::vector<float> tone(double rate, double hz, double amplitude, double phase, size_t n) {
    std::vector<float> v(n);
    for (size_t i = 0; i < n; ++i) v[i] = float(amplitude * std::cos(2 * kPi * hz * double(i) / rate + phase));
    return v;
}

static void testVersionAndComplex() {
    CHECK(n60_anc_design_abi_version() == N60_ANC_DESIGN_ABI_VERSION, "version");
    const n60_anc_complex a{3, 4}, b{1, -2};
    CHECK(n60_anc_complex_abs(a) == 5.0, "abs");
    CHECK(std::fabs(n60_anc_complex_db(a) - 20 * std::log10(5.0)) < 1e-12, "db");
    CHECK(n60_anc_complex_db(n60_anc_complex{0, 0}) == -300.0, "db floor");
    CHECK(std::fabs(n60_anc_complex_arg(n60_anc_complex{0, 1}) - kPi / 2) < 1e-15, "arg");
    const n60_anc_complex m = n60_anc_complex_mul(a, b);
    CHECK(m.re == 11 && m.im == -2, "mul %g %g", m.re, m.im);
    const n60_anc_complex q = n60_anc_complex_div(m, b);
    CHECK(std::fabs(q.re - 3) < 1e-12 && std::fabs(q.im - 4) < 1e-12, "div");
    CHECK(std::isnan(n60_anc_complex_div(a, n60_anc_complex{0, 0}).re), "div by zero is NaN");
    n60_anc_complex u{};
    CHECK(n60_anc_complex_unit(a, &u) == 1 && std::fabs(u.re - 0.6) < 1e-15 && std::fabs(u.im - 0.8) < 1e-15, "unit");
    CHECK(n60_anc_complex_unit(n60_anc_complex{1e-13, 0}, &u) == 0, "tiny has no unit");
    const n60_anc_complex l = n60_anc_complex_limit(a, 1.0);
    CHECK(std::fabs(n60_anc_complex_abs(l) - 1.0) < 1e-15, "limit");
    CHECK(n60_anc_complex_limit(a, 10.0).re == 3.0, "limit leaves small values");
    CHECK(std::fabs(n60_anc_db_to_linear(-20) - 0.1) < 1e-15, "db to linear");
}

static void testFirBinAndPhasorAtRates() {
    for (double rate : kRates) {
        // A pure delay of D frames has H = e^{-jwD}.
        const uint32_t delay = uint32_t(rate / 4800.0);
        std::vector<float> ir(delay + 8, 0.0f);
        ir[delay] = 0.5f;
        n60_anc_complex h{};
        CHECK(n60_aqz_fir_bin(ir.data(), uint32_t(ir.size()), 60.0, rate, &h) == N60_ANC_DESIGN_OK, "bin %g", rate);
        const double w = 2 * kPi * 60.0 / rate;
        CHECK(std::fabs(h.re - 0.5 * std::cos(w * delay)) < 1e-9 && std::fabs(h.im + 0.5 * std::sin(w * delay)) < 1e-9,
              "delay bin %g", rate);
        // Hann projection of A cos(wn + phi) returns about A e^{j phi}.
        const size_t n = size_t(rate * 0.5);
        const std::vector<float> x = tone(rate, 73.0, 0.25, 0.7, n);
        n60_anc_complex p{};
        CHECK(n60_aqz_tone_phasor(x.data(), uint32_t(n), 73.0, rate, &p) == N60_ANC_DESIGN_OK, "phasor %g", rate);
        CHECK(std::fabs(n60_anc_complex_abs(p) - 0.25) < 2e-3, "phasor magnitude %g: %g", rate, n60_anc_complex_abs(p));
        CHECK(std::fabs(n60_anc_complex_arg(p) - 0.7) < 1e-2, "phasor phase %g", rate);
        // Sub-bin refinement finds the tone near a coarse guess.
        double hz = 0;
        CHECK(n60_aqz_refine_tone_hz(x.data(), uint32_t(n), rate, 72.6, &hz) == N60_ANC_DESIGN_OK, "refine %g", rate);
        CHECK(std::fabs(hz - 73.0) < 0.1, "refined %g: %g", rate, hz);
        // Shared clock: a window starting k frames later is rotated back by e^{-jwk}.
        const uint64_t first = uint64_t(rate * 1.37);
        const n60_anc_complex shared = n60_aqz_shared_clock_phasor(polar(1, 0.3), 50.0, first, rate);
        const double expected = std::remainder(0.3 - 2 * kPi * 50.0 * (double(first) / rate), 2 * kPi);
        CHECK(std::fabs(std::remainder(n60_anc_complex_arg(shared) - expected, 2 * kPi)) < 1e-9, "shared clock %g", rate);
    }
    std::vector<float> nan(300, 0.0f);
    nan[3] = NAN;
    n60_anc_complex p{};
    CHECK(n60_aqz_fir_bin(nan.data(), 300, 60, 48000, &p) == N60_AQZ_ERR_SIGNAL, "non-finite bin");
    std::vector<float> flat(9000, 0.0f);
    double hz = 0;
    CHECK(n60_aqz_refine_tone_hz(flat.data(), 9000, 48000, 60, &hz) == N60_AQZ_ERR_SIGNAL, "silence has no peak");
}

static void testPhaseBasis() {
    const n60_anc_complex scheduled = polar(0.01, 0.4), observed = polar(0.3, 1.1);
    n60_anc_complex basis{};
    CHECK(n60_aqz_phase_basis(observed, scheduled, &basis) == N60_ANC_DESIGN_OK, "basis");
    CHECK(std::fabs(n60_anc_complex_arg(basis) - 0.7) < 1e-12 && std::fabs(n60_anc_complex_abs(basis) - 1) < 1e-12,
          "basis value");
    n60_anc_complex c{};
    CHECK(n60_aqz_runtime_coefficient(polar(2, 1.0), basis, &c) == N60_ANC_DESIGN_OK, "coefficient");
    CHECK(std::fabs(n60_anc_complex_arg(c) - 0.3) < 1e-12, "coefficient phase");
    CHECK(n60_aqz_phase_basis(polar(1e-9, 0), scheduled, &basis) == N60_AQZ_ERR_DISTURBANCE, "tiny observed");
    CHECK(n60_aqz_runtime_coefficient(polar(1, 0), n60_anc_complex{0, 0}, &c) == N60_AQZ_ERR_DISTURBANCE, "no basis");
}

static void testStereoSolve() {
    n60_aqz_stereo_input in{};
    in.disturbance = polar(0.02, 0.5);
    in.leftPath = polar(0.8, -0.4);
    in.rightPath = polar(0.6, 0.9);
    in.availableInjectionPeak = 0.1;
    in.perTonePeakDBFS = -24;
    in.aggregatePeakDBFS = -18;
    in.regularization = 0.05;
    in.targetReductionDB = 12;
    in.bassMode = N60_ANC_BASS_FREE;
    in.lambdaScale = 1;
    n60_aqz_stereo_result r{};
    CHECK(n60_aqz_solve_stereo(&in, &r) == N60_ANC_DESIGN_OK, "solve");
    // The target bisection stops at the configured reduction (within the 48-step resolution).
    CHECK(std::fabs(r.predictedReductionDB - 12) < 1e-6, "target reduction %g", r.predictedReductionDB);
    CHECK(r.safetyScale > 0 && r.safetyScale <= 1, "scale");
    const n60_anc_complex residual = n60_anc_complex_add(
        in.disturbance, n60_anc_complex_add(n60_anc_complex_mul(in.leftPath, r.left), n60_anc_complex_mul(in.rightPath, r.right)));
    CHECK(std::fabs(residual.re - r.predictedResidual.re) < 1e-15, "residual");
    // Common mode drives one weight into both.
    in.bassMode = N60_ANC_BASS_COMMON;
    CHECK(n60_aqz_solve_stereo(&in, &r) == N60_ANC_DESIGN_OK && r.left.re == r.right.re && r.left.im == r.right.im,
          "common mode");
    // A large disturbance is held to the per-tone peak.
    in.bassMode = N60_ANC_BASS_FREE;
    in.disturbance = polar(5, 0);
    CHECK(n60_aqz_solve_stereo(&in, &r) == N60_ANC_DESIGN_OK, "large");
    CHECK(std::fmax(n60_anc_complex_abs(r.left), n60_anc_complex_abs(r.right)) <= n60_anc_db_to_linear(-24) + 1e-12,
          "per-tone cap");
    CHECK(r.safetyScale < 1, "capped scale");
    in.availableInjectionPeak = 0;
    CHECK(n60_aqz_solve_stereo(&in, &r) == N60_AQZ_ERR_HEADROOM, "no headroom");
    in.availableInjectionPeak = 0.1;
    in.leftPath = n60_anc_complex{0, 0};
    in.rightPath = n60_anc_complex{0, 0};
    CHECK(n60_aqz_solve_stereo(&in, &r) == N60_AQZ_ERR_PATH, "no path");
    in.disturbance = n60_anc_complex{0, 0};
    CHECK(n60_aqz_solve_stereo(&in, &r) == N60_AQZ_ERR_DISTURBANCE, "no disturbance");
    // Available peak: -12 dB program headroom leaves 1 - 10^(-12/20), capped at the -18 dBFS aggregate.
    CHECK(std::fabs(n60_aqz_available_injection_peak(-12, 0, -18) - n60_anc_db_to_linear(-18)) < 1e-15, "aggregate cap");
    CHECK(std::fabs(n60_aqz_available_injection_peak(-1, 0, -6) - (1 - n60_anc_db_to_linear(-1))) < 1e-15, "margin");
    CHECK(n60_aqz_available_injection_peak(-6, 6, -18) == 0, "recovered to full scale");
}

static void testToneLimits() {
    const n60_anc_complex l[2] = {polar(0.05, 0), polar(0.05, 1)}, r[2] = {polar(0.01, 0), polar(0.02, 0)};
    CHECK(n60_aqz_tones_within_limits(l, r, 2, -24, -18) == 1, "within");
    CHECK(std::fabs(n60_aqz_maximum_source_magnitude(l, r, 2) - 0.1) < 1e-15, "maximum source");
    const n60_anc_complex big[1] = {polar(0.07, 0)};
    CHECK(n60_aqz_tones_within_limits(big, r, 1, -24, -18) == 0, "per tone over");
    const n60_anc_complex three[3] = {polar(0.06, 0), polar(0.06, 0), polar(0.06, 0)};
    CHECK(n60_aqz_tones_within_limits(three, three, 3, -24, -18) == 0, "aggregate over");
}

static void testSpatial() {
    n60_aqz_spatial_seat seats[3];
    for (int i = 0; i < 3; ++i) {
        seats[i].weight = 1.0 + 0.5 * i;
        seats[i].disturbance = polar(0.02 * (1 + 0.1 * i), 0.3 * i);
        seats[i].left = polar(0.7 + 0.05 * i, -0.2 * i);
        seats[i].right = polar(0.5 - 0.05 * i, 0.4 + 0.1 * i);
    }
    n60_aqz_spatial_options o{};
    o.regularization = 0.05;
    o.bassMode = N60_ANC_BASS_FREE;
    o.lambdaScale = 1;
    o.perTonePeakDBFS = -24;
    o.aggregatePeakDBFS = -18;
    o.availableInjectionPeak = 0.1;
    o.maximumSeatRegressionDB = 1;
    o.minimumWeightedReductionDB = 3;
    o.targetReductionDB = 10;
    n60_aqz_spatial_result r{};
    double red[3], before[3], after[3];
    CHECK(n60_aqz_spatial_solve(seats, 3, &o, &r, red, before, after) == N60_ANC_DESIGN_OK, "spatial");
    CHECK(r.weightedReductionDB >= 3 && r.worstSeatReductionDB >= -1, "gates %g %g", r.weightedReductionDB,
          r.worstSeatReductionDB);
    double worst = INFINITY;
    for (int i = 0; i < 3; ++i) {
        worst = std::fmin(worst, red[i]);
        CHECK(std::fabs(red[i] - 20 * std::log10(before[i] / after[i])) < 1e-9, "seat row %d", i);
    }
    CHECK(worst == r.worstSeatReductionDB, "worst row");
    o.bassMode = N60_ANC_BASS_COMMON;
    CHECK(n60_aqz_spatial_solve(seats, 3, &o, &r, red, before, after) == N60_ANC_DESIGN_OK && r.left.re == r.right.re,
          "spatial common");
    o.minimumWeightedReductionDB = 200;
    CHECK(n60_aqz_spatial_solve(seats, 3, &o, &r, red, before, after) == N60_AQZ_ERR_BENEFIT, "no benefit");
    o.minimumWeightedReductionDB = 3;
    o.availableInjectionPeak = 0;
    CHECK(n60_aqz_spatial_solve(seats, 3, &o, &r, red, before, after) == N60_AQZ_ERR_HEADROOM, "spatial headroom");
    CHECK(n60_aqz_spatial_solve(seats, 0, &o, &r, red, before, after) == N60_ANC_DESIGN_ERR_ARGUMENT, "no seats");
}

static void testSurveyStats() {
    n60_aqz_phasor_pair pair{};
    CHECK(n60_aqz_phasor_pair_stats(polar(1, 0.1), polar(1.1, 0.3), &pair) == N60_ANC_DESIGN_OK, "pair");
    CHECK(std::fabs(pair.angleRadians - 0.2) < 1e-12, "pair angle");
    CHECK(std::fabs(pair.variationDB - 20 * std::log10(1.1)) < 1e-12, "pair variation");
    CHECK(std::fabs(pair.coherence - 0.9) < 1e-12, "pair coherence");
    CHECK(n60_aqz_phasor_pair_stats(n60_anc_complex{0, 0}, polar(1, 0), &pair) == N60_AQZ_ERR_DISTURBANCE, "pair zero");
    n60_aqz_anchor_closure c{};
    CHECK(n60_aqz_anchor_closure_stats(polar(1, 0), polar(1, 0), polar(1, 0.1), polar(1, 0.1), &c) == N60_ANC_DESIGN_OK,
          "closure");
    CHECK(std::fabs(c.closureRadians - 0.1) < 1e-12 && std::fabs(c.amplitudeDriftDB) < 1e-12
              && std::fabs(c.closureCoherence - 0.95) < 1e-12, "closure values");
}

static void testNoiseSurvey() {
    // IEC 61672 table values.
    CHECK(std::fabs(n60_aqz_a_weighting_db(1000)) < 0.01, "A 1k");
    CHECK(std::fabs(n60_aqz_a_weighting_db(100) + 19.1) < 0.15, "A 100");
    CHECK(std::fabs(n60_aqz_c_weighting_db(31.5) + 3.0) < 0.15, "C 31.5");
    CHECK(n60_aqz_a_weighting_db(0) == -200, "A at 0");
    CHECK(std::fabs(n60_aqz_bark_to_hz(n60_aqz_bark(440)) - 440) < 1e-6, "Bark inverse");
    CHECK(n60_aqz_threshold_in_quiet_db(50) > 30, "threshold at 50 Hz");
    const double c1k = 1000, l40 = 40;
    CHECK(std::fabs(n60_aqz_loudness_sone(&c1k, &l40, 1) - 1.0) < 0.35, "about 1 sone at 40 dB");
    const double l50 = 50;
    CHECK(n60_aqz_loudness_sone(&c1k, &l50, 1) > n60_aqz_loudness_sone(&c1k, &l40, 1), "louder");
    const double cs[2] = {1000, 1000}, ls[2] = {60, 60};
    CHECK(std::fabs(n60_aqz_weighted_level_db(cs, ls, 2, 0) - (60 + 10 * std::log10(2.0))) < 0.01, "power sum");
    CHECK(n60_aqz_weighted_level_db(cs, ls, 0, 1) == -200, "empty");
    n60_aqz_noise_band_result r{};
    n60_aqz_noise_band(60, 70, 1, 40, 0, 0, &r);
    CHECK(r.noiseClass == N60_AQZ_NOISE_CANCELLABLE_TONAL && r.predictedReductionDB == 25, "tonal capped");
    n60_aqz_noise_band(60, 50, 5, 40, 1, 0.9, &r);
    CHECK(r.noiseClass == N60_AQZ_NOISE_NEEDS_REFERENCE
              && r.predictedReductionDB == std::fmin(n60_anc_upstream_reduction_bound_db(0.9), 10.0), "reference");
    n60_aqz_noise_band(60, 50, 5, 40, 0, 0, &r);
    CHECK(r.predictedReductionDB == 0, "no reference no reduction");
    n60_aqz_noise_band(400, 60, 1, 30, 0, 0, &r);
    CHECK(r.noiseClass == N60_AQZ_NOISE_ABOVE_ENVELOPE && r.suggestMasking == 1, "masking");
    n60_aqz_noise_band(15, 60, 1, 30, 0, 0, &r);
    CHECK(r.noiseClass == N60_AQZ_NOISE_NEGLIGIBLE, "below envelope");
    n60_aqz_noise_band(60, 44, 1, 40, 0, 0, &r);
    CHECK(r.noiseClass == N60_AQZ_NOISE_NEGLIGIBLE, "near floor");
}

static void testBusScalarsAtRates() {
    for (double rate : kRates) {
        N60SpeakerDriverBusScalars s{};
        CHECK(N60SpeakerDriverProcessingBusScalars(2.5, -6, -3, rate, &s), "scalars %g", rate);
        const double exact = 2.5 * rate / 1000.0;
        CHECK(s.integerDelayFrames == uint32_t(std::floor(exact)), "integer delay %g", rate);
        CHECK(s.fractionalDelay == float(exact - std::floor(exact)), "fraction %g", rate);
        CHECK(s.trimLinear == float(std::pow(10.0, -6 / 20.0)), "trim %g", rate);
        CHECK(s.limiterThresholdLinear == float(std::pow(10.0, -3 / 20.0)), "threshold %g", rate);
        CHECK(s.limiterReleaseCoefficient == float(std::exp(-1.0 / (0.050 * rate))), "release %g", rate);
        // The coefficient is the 50 ms one-pole: after 50 ms of release the gap closes by 1 / e.
        const double gap = std::pow(double(s.limiterReleaseCoefficient), 0.050 * rate);
        CHECK(std::fabs(gap - std::exp(-1.0)) < 1e-3, "50 ms time constant %g: %g", rate, gap);
        N60SpeakerDriverProcessingSnapshot snap = N60SpeakerDriverProcessingSnapshotMakeBypassed();
        CHECK(N60SpeakerDriverProcessingSnapshotSetBus(&snap, 0, true, nullptr, 0, s.trimLinear, false, s.integerDelayFrames,
                                                       s.fractionalDelay, true, s.limiterThresholdLinear,
                                                       s.limiterReleaseCoefficient), "snapshot accepts %g", rate);
    }
    N60SpeakerDriverBusScalars s{};
    CHECK(!N60SpeakerDriverProcessingBusScalars(-1, 0, 0, 48000, &s), "negative delay");
    CHECK(!N60SpeakerDriverProcessingBusScalars(51, 0, 0, 384000, &s), "delay over the line");
    CHECK(!N60SpeakerDriverProcessingBusScalars(NAN, 0, 0, 48000, &s), "NaN delay");
    CHECK(!N60SpeakerDriverProcessingBusScalars(1, 0, 0, 48000, nullptr), "null out");
}

int main() {
    testVersionAndComplex();
    testFirBinAndPhasorAtRates();
    testPhaseBasis();
    testStereoSolve();
    testToneLimits();
    testSpatial();
    testSurveyStats();
    testNoiseSurvey();
    testBusScalarsAtRates();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("anc quiet zone: ok\n");
    return 0;
}
