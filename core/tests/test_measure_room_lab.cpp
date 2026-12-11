// E21 S15 part 3f (G106): room-treatment, room-geometry, subwoofer-alignment and measurement-lab maths, moved from the
// shell's RoomTreatmentAdvisor, RoomGeometryPlacement, CoherentSubwooferAlignment (and its verifiers) and the
// speaker measurement lab. Rate-dependent cases run at the eight standard rates.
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

// Seeded uniform noise in [-1, 1).
static double noise(uint64_t &state) {
    state = state * 6364136223846793005ull + 1442695040888963407ull;
    return static_cast<double>(state >> 11) / 4503599627370496.0 - 1.0;
}

static void testDecay() {
    for (double rate : kRates) {
        // Exponentially decaying noise with a 0.4 s RT60 after a direct sound 5 ms in.
        const double rt60 = 0.4;
        const size_t count = static_cast<size_t>(rate * 0.8);
        const uint64_t direct = static_cast<uint64_t>(rate * 0.005);
        std::vector<float> ir(count, 0.0f);
        uint64_t seed = 12345;
        for (size_t i = direct; i < count; ++i) {
            const double t = static_cast<double>(i - direct) / rate;
            ir[i] = static_cast<float>(noise(seed) * std::pow(10.0, -3 * t / rt60));
        }
        double measured = 0, r2 = 0;
        CHECK(n60_measure_band_decay_t20(ir.data(), count, rate, direct, 500, 4.318, 0.9, &measured, &r2) ==
                  N60_MEASURE_OK,
              "T20 at %g", rate);
        CHECK(std::fabs(measured - rt60) < 0.06, "RT60 %g at %g", measured, rate);
        CHECK(r2 > 0.95 && r2 <= 1, "fit %g at %g", r2, rate);
        CHECK(n60_measure_band_decay_t20(ir.data(), count, rate, count, 500, 4.318, 0.9, &measured, &r2) ==
                  N60_MEASURE_ERR_ARGUMENT,
              "direct past the end at %g", rate);
        CHECK(n60_measure_band_decay_t20(ir.data(), direct + 10, rate, direct, 500, 4.318, 0.9, &measured, &r2) ==
                  N60_MEASURE_ERR_ARGUMENT,
              "too short after the direct sound at %g", rate);
        std::vector<float> silent(count, 0.0f);
        CHECK(n60_measure_band_decay_t20(silent.data(), count, rate, direct, 500, 4.318, 0.9, &measured, &r2) ==
                  N60_MEASURE_ERR_SIZE,
              "silence has no decay at %g", rate);

        // Early reflection: half-amplitude copy 5 ms after the direct sound.
        std::vector<float> spikes(count, 0.0f);
        spikes[direct] = 1;
        const uint64_t late = direct + static_cast<uint64_t>(std::round(rate * 0.005));
        spikes[late] = -0.5f;
        double delay = 0, level = 0;
        CHECK(n60_measure_early_reflection(spikes.data(), count, rate, direct, &delay, &level) == N60_MEASURE_OK,
              "reflection at %g", rate);
        CHECK(std::fabs(delay - 5) < 1000 / rate, "delay %g at %g", delay, rate);
        CHECK(std::fabs(level - 20 * std::log10(0.5)) < 1e-6, "level %g at %g", level, rate);
        spikes[late] = 0;
        CHECK(n60_measure_early_reflection(spikes.data(), count, rate, direct, &delay, &level) == N60_MEASURE_ERR_SIZE,
              "no reflection at %g", rate);
    }
}

static void testInterpolationAndContrast() {
    const double f[3] = {100, 200, 400}, db[3] = {0, 6, 0};
    double out = 0;
    CHECK(n60_measure_log_interp_db(f, db, 3, std::sqrt(100.0 * 200), &out) == N60_MEASURE_OK && std::fabs(out - 3) < 1e-12,
          "log midpoint");
    CHECK(n60_measure_log_interp_db(f, db, 3, 400, &out) == N60_MEASURE_OK && out == 0, "top end");
    CHECK(n60_measure_log_interp_db(f, db, 3, 50, &out) == N60_MEASURE_ERR_ARGUMENT, "below range");
    double odd[5] = {5, 1, 4, 2, 3}, even[4] = {4, 1, 3, 2};
    CHECK(n60_measure_median(odd, 5) == 3 && n60_measure_median(even, 4) == 2.5, "median");
    const double freqs[6] = {60, 80, 100, 120, 140, 400};
    const double values[6] = {-2, 0, NAN, 2, 4, 50};
    double scratch[6];
    CHECK(n60_measure_local_contrast_db(freqs, values, 6, 100, -10, 3, scratch, &out) == N60_MEASURE_OK, "contrast");
    // Neighbours inside 70.7..141.4 Hz: 80, 120 and 140 Hz (the NaN is skipped), median 2.
    CHECK(out == -10 - 2, "contrast against the neighbour median (%g)", out);
    CHECK(n60_measure_local_contrast_db(freqs, values, 6, 100, -10, 5, scratch, &out) == N60_MEASURE_ERR_SIZE,
          "too few neighbours");
}

static void testRoomModes() {
    const double w = 5, l = 4, h = 3, c = 343;
    const uint32_t n = n60_measure_room_modes(w, l, h, c, 200, 6, nullptr, 0);
    uint32_t brute = 0;
    for (int x = 0; x <= 6; ++x)
        for (int y = 0; y <= 6; ++y)
            for (int z = 0; z <= 6; ++z) {
                if (x + y + z == 0) continue;
                if (c / 2 * std::sqrt(std::pow(x / w, 2) + std::pow(y / l, 2) + std::pow(z / h, 2)) <= 200) ++brute;
            }
    CHECK(n == brute && n > 10, "mode count %u vs %u", n, brute);
    std::vector<n60_measure_room_mode> modes(n);
    CHECK(n60_measure_room_modes(w, l, h, c, 200, 6, modes.data(), n) == n, "fill");
    bool axial = false;
    for (const auto &m : modes) {
        if (m.nx == 1 && m.ny == 0 && m.nz == 0) axial = std::fabs(m.hz - 34.3) < 1e-9 && m.nonzero == 1;
        CHECK(m.hz <= 200 && m.nonzero == (m.nx != 0) + (m.ny != 0) + (m.nz != 0), "mode fields");
    }
    CHECK(axial, "first length mode at 34.3 Hz");
    const double dims[3] = {w, l, h}, corner[3] = {0, 0, 0}, middle[3] = {2.5, 2, 1.5};
    const n60_measure_room_mode first = {1, 0, 0, 1, 34.3};
    CHECK(n60_measure_room_mode_shape(&first, corner, dims) == 1, "corner antinode");
    CHECK(std::fabs(n60_measure_room_mode_shape(&first, middle, dims)) < 1e-15, "middle node");
    CHECK(std::fabs(n60_measure_room_modal_coupling(&first, corner, corner, middle, dims) - 0.5) < 1e-15, "coupling");
    CHECK(n60_measure_frequency_proximity(100, 100, 0.1) == 1, "exact match");
    CHECK(n60_measure_frequency_proximity(100, 120, 0.1) == 0, "outside tolerance");
    CHECK(n60_measure_room_modes(0, l, h, c, 200, 6, nullptr, 0) == 0, "zero width");

    // Two seats 2 dB apart at every point, two captures each: spread is 1 dB RMS.
    const double mags[4 * 3] = {0, 1, 2, 0, 1, 2, 2, 3, 4, 2, 3, 4};
    const uint32_t seat[4] = {0, 0, 1, 1}, points[2] = {0, 2};
    CHECK(std::fabs(n60_measure_interseat_rms_db(mags, 4, 3, seat, 2, points, 2) - 1) < 1e-15, "inter-seat RMS");
    const uint32_t lonely[4] = {0, 0, 0, 0};
    CHECK(std::isnan(n60_measure_interseat_rms_db(mags, 4, 3, lonely, 2, points, 2)), "a seat with no captures");
    const double lo[3] = {-2, 0, 2}, hi[3] = {2, 4, 6};
    const uint32_t all[3] = {0, 1, 2};
    CHECK(std::fabs(n60_measure_angle_interp_mean_abs_db(lo, hi, all, 3, 0, 30, 15) - (0 + 2 + 4) / 3.0) < 1e-15,
          "angle interpolation");
}

static void testSubwoofer() {
    CHECK(std::fabs(n60_measure_sub_coherence_energy(0, 0) - 1) < 1e-15, "in phase is ideal");
    CHECK(n60_measure_sub_coherence_energy(0, kPi) == 1e-12, "opposed cancels to the floor");
    CHECK(n60_measure_sub_crossover_weight(80, 80, 0.5) == 1, "weight at the crossover");
    CHECK(n60_measure_sub_crossover_weight(160, 80, 0.5) == 0.05, "weight floor an octave away");
    CHECK(n60_measure_energy_ratio_db(1, 0) == -HUGE_VAL, "no weight");
    std::vector<double> f, rel, phase;
    for (double x = 20; x <= 320; x *= std::pow(2.0, 1.0 / 12.0)) {
        f.push_back(x);
        rel.push_back(0);
        phase.push_back(2 * kPi * x * 0.002);  // a 2 ms lag the score should remove
    }
    const uint32_t count = static_cast<uint32_t>(f.size());
    const uint32_t used = n60_measure_sub_band_indices(f.data(), count, 80, 1, nullptr);
    std::vector<uint32_t> idx(used);
    CHECK(n60_measure_sub_band_indices(f.data(), count, 80, 1, idx.data()) == used && used >= 11, "band indices %u", used);
    for (uint32_t i : idx) CHECK(f[i] >= 80 / std::sqrt(2.0) - 1e-9 && f[i] <= 80 * std::sqrt(2.0) + 1e-9, "inside");
    const double aligned = n60_measure_sub_coherence_score_db(f.data(), rel.data(), phase.data(), f.size(), 80, 0.002, 0, 0.5);
    const double wrong = n60_measure_sub_coherence_score_db(f.data(), rel.data(), phase.data(), f.size(), 80, 0.002, 1, 0.5);
    CHECK(std::fabs(aligned) < 1e-9, "aligned score 0 dB (%g)", aligned);
    CHECK(wrong < -20, "flipped polarity cancels (%g)", wrong);

    // After applying 1.5 ms of delay and a flip, the after phase moves by exactly the expected amount.
    std::vector<double> afterPhase(count), afterDB(count, 0.25);
    for (uint32_t i = 0; i < count; ++i) afterPhase[i] = phase[i] - 2 * kPi * f[i] * 0.0015 + kPi;
    n60_measure_sub_pair_verification v{};
    v.struct_size = sizeof v;
    CHECK(n60_measure_sub_pair_verify(f.data(), rel.data(), phase.data(), afterDB.data(), afterPhase.data(), count, 80, 1,
                                      1.5, 1, &v) == N60_MEASURE_OK,
          "verify");
    CHECK(v.point_count == used, "verify points");
    CHECK(v.phase_tracking_rms_radians < 1e-9, "phase tracks (%g)", v.phase_tracking_rms_radians);
    CHECK(std::fabs(v.magnitude_tracking_rms_db - 0.25) < 1e-12, "magnitude change RMS");
    CHECK(std::fabs(v.before_db - n60_measure_energy_ratio_db(v.before_energy, v.weight)) < 1e-15, "before dB");
    afterPhase[idx[0]] = NAN;
    n60_measure_sub_pair_verify(f.data(), rel.data(), phase.data(), afterDB.data(), afterPhase.data(), count, 80, 1, 1.5,
                                1, &v);
    CHECK(v.phase_tracking_rms_radians == HUGE_VAL, "non-finite phase reads infinite");
    v.struct_size = 0;
    CHECK(n60_measure_sub_pair_verify(f.data(), rel.data(), phase.data(), afterDB.data(), afterPhase.data(), count, 80, 1,
                                      1.5, 1, &v) == N60_MEASURE_ERR_ARGUMENT,
          "struct_size");
}

static void testCircularAndLab() {
    CHECK(std::fabs(n60_measure_phase_wrap(3 * kPi / 2) + kPi / 2) < 1e-12, "wrap");
    const double a[2] = {kPi - 0.1, 0}, b[2] = {-kPi + 0.1, 1};
    double d[2];
    n60_measure_phase_difference(a, b, 2, d);
    CHECK(std::fabs(d[0] + 0.2) < 1e-12 && std::fabs(d[1] + 1) < 1e-12, "difference wraps");
    const double around[2] = {kPi - 0.1, -kPi + 0.1};
    CHECK(std::fabs(std::fabs(n60_measure_circular_mean(around, 2)) - kPi) < 1e-12, "circular mean across the seam");
    CHECK(std::fabs(n60_measure_circular_consistency(around, 2) - std::cos(0.1)) < 1e-12, "consistency");
    const double opposed[2] = {0, kPi};
    CHECK(n60_measure_circular_consistency(opposed, 2) < 1e-12, "opposed phases are inconsistent");
    // Two rows by two columns, row-major: column 0 agrees, column 1 is opposed.
    const double grid[4] = {0.3, 0, 0.3, kPi};
    CHECK(std::fabs(n60_measure_mean_circular_consistency(grid, 2, 2) - 0.5) < 1e-12, "mean consistency");
    const double values[4] = {1, 10, 3, 14};
    CHECK(std::fabs(n60_measure_rms_deviation_from_mean(values, 2, 2) - std::sqrt((1 + 1 + 4 + 4) / 4.0)) < 1e-12,
          "rms deviation");
    const double bad[2] = {1, NAN};
    CHECK(n60_measure_rms_deviation_from_mean(bad, 1, 2) == HUGE_VAL, "non-finite deviation");
    CHECK(std::isnan(n60_measure_mean_circular_consistency(bad, 1, 2)), "non-finite consistency");
    CHECK(n60_measure_mean(values, 4) == 7, "mean");

    for (double rate : kRates) {
        // Acoustic and reference phases that carry only their own arrival times (3 ms and 2 ms): removing each
        // arrival leaves zero phase.
        const double freqs[3] = {100, 1000, rate * 0.25};
        double ap[3], rp[3], adb[3] = {-3, -3, -3}, rdb[3] = {0, 0, 0};
        for (int i = 0; i < 3; ++i) {
            rp[i] = 2 * kPi * freqs[i] * 0.002;
            ap[i] = 2 * kPi * freqs[i] * 0.003;
        }
        double mag[3] = {}, re[3] = {}, im[3] = {}, angle[3];
        n60_measure_reference_corrected_accumulate(freqs, ap, rp, adb, rdb, 3, 0.003, 0.002, 2, mag, re, im);
        n60_measure_reference_corrected_accumulate(freqs, ap, rp, adb, rdb, 3, 0.003, 0.002, 2, mag, re, im);
        n60_measure_complex_angle(re, im, 3, angle);
        for (int i = 0; i < 3; ++i) {
            CHECK(std::fabs(mag[i] + 3) < 1e-12 && std::fabs(re[i] - 1) < 1e-9, "corrected mean at %g", rate);
            CHECK(std::fabs(angle[i]) < 1e-6, "corrected phase %g at %g", angle[i], rate);
        }
    }
    double re[2] = {}, im[2] = {};
    const double adb[2] = {-6.0206, 0}, rdb[2] = {0, 0}, ap[2] = {kPi / 2, 0}, rp[2] = {0, 0};
    n60_measure_reference_aligned_accumulate(adb, rdb, ap, rp, 2, 1, re, im);
    CHECK(std::fabs(re[0]) < 1e-12 && std::fabs(im[0] - 0.5) < 1e-4 && re[1] == 1, "aligned accumulate");

    const double ar[2] = {1, 1}, ai[2] = {0, 0}, br[2] = {1, 1}, bi[2] = {0, 0}, f[2] = {100, 250};
    CHECK(n60_measure_pair_coherence_deficit_db(ar, ai, br, bi, f, 2, 0, 0, 0) == 0, "in phase has no deficit");
    CHECK(n60_measure_pair_coherence_deficit_db(ar, ai, br, bi, f, 2, 0, 0, 1) > 200, "inverted cancels");
    // A 2 ms delay on the second way of 250 Hz turns it by 180 degrees; at 100 Hz by 72 degrees.
    const double deficit = n60_measure_pair_coherence_deficit_db(ar, ai, br, bi, f, 2, 0.002, 2, 0);
    const double at100 = 20 * std::log10(2 / std::hypot(1 + std::cos(0.4 * kPi), std::sin(0.4 * kPi)));
    CHECK(deficit > 100 && std::isfinite(deficit), "delayed second way (%g)", deficit);
    const double first = n60_measure_pair_coherence_deficit_db(ar, ai, br, bi, f, 1, 0.002, 1, 0);
    CHECK(std::fabs(first - at100) < 1e-9, "delay on the first way (%g vs %g)", first, at100);
}

int main() {
    testDecay();
    testInterpolationAndContrast();
    testRoomModes();
    testSubwoofer();
    testCircularAndLab();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core_measure_room_lab: ok\n");
    return 0;
}
