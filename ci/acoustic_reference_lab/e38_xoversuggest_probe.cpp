// E38 S11: suggested crossover frequency, acoustic reference-lab probe (multiroom, eight standard rates).
//
// Mains/sub: for each rate the probe builds the multiroom reference room with two mains and one sub at three seats
// (modal variation between seats, the default reflections and diffuse tail), then filters every path with the
// speaker's own roll-off by direct-form biquads: the mains a Linkwitz-Riley 4 high-pass at 70 Hz, the sub a
// Linkwitz-Riley 4 low-pass at 200 Hz. It runs n60_correct_bass_suggest and, independently, a brute-force scan: every
// 1/12-octave candidate through the public n60_correct_bass_optimise with the fixed 20-180 Hz fit band, scored as
// target_rms_after_db + seat_std_after_db, best score with ties within 0.1 dB nearest 80 Hz. One line per rate:
//   case <rate> <status> <reason> <f_m> <f_s> <range_low> <range_high> <count> <suggested> <brute> <max_score_diff_db>
//        <min_candidate> <max_candidate>
//
// Multi-way: a woofer (Butterworth 2 high-pass 40 Hz, low-pass 6 kHz) and a tweeter (Butterworth 2 high-pass
// 1.2 kHz, 4 dB more sensitive), each response evaluated by the probe from the biquads' z-domain transfer function on
// a 1/24-octave list, then n60_correct_way_suggest with LR4. One line per rate:
//   way <rate> <status> <reason> <woofer_high> <tweeter_low> <range_low> <range_high> <suggested>
// The Python driver holds the analytic references and limits.
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/correct.h"
#include "n60/measure.h"
#include "n60/xover.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
static const uint32_t kSeats = 3;
static const uint32_t kSources = 3;

static void filterInPlace(const n60_xover_cascade &c, std::vector<double> &x) {
    for (uint32_t s = 0; s < c.count; ++s) {
        const n60_xover_biquad &q = c.sections[s];
        double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
        for (double &v : x) {
            const double y = q.b0 * v + q.b1 * x1 + q.b2 * x2 - q.a1 * y1 - q.a2 * y2;
            x2 = x1;
            x1 = v;
            y2 = y1;
            y1 = y;
            v = y;
        }
    }
}

// |H(e^jw)|^2 of a cascade from its own coefficients.
static double cascadePower(const n60_xover_cascade &c, double hz, double fs) {
    const std::complex<double> z1 = std::polar(1.0, -2.0 * kPi * hz / fs);
    const std::complex<double> z2 = z1 * z1;
    double power = 1.0;
    for (uint32_t s = 0; s < c.count; ++s) {
        const n60_xover_biquad &q = c.sections[s];
        power *= std::norm((q.b0 + q.b1 * z1 + q.b2 * z2) / (1.0 + q.a1 * z1 + q.a2 * z2));
    }
    return power;
}

static double score(const n60_correct_problem &problem, const n60_correct_bass_params &base, double fc,
                    std::vector<n60_correct_design_grid> &grids, int32_t &status) {
    n60_correct_bass_params q = base;
    q.crossover_hz = fc;
    q.fit_low_hz = N60_CORRECT_SUGGEST_FIT_LOW_HZ;
    q.fit_high_hz = N60_CORRECT_SUGGEST_FIT_HIGH_HZ;
    q.fir_high_hz = std::max(2.0 * fc, N60_CORRECT_SUGGEST_FIT_HIGH_HZ);
    n60_correct_bass_report report{};
    status = n60_correct_bass_optimise(&problem, &q, grids.data(), &report, nullptr, nullptr);
    return report.target_rms_after_db + report.seat_std_after_db;
}

static int mainsSub(double fs) {
    n60_measure_multiroom_params room{};
    n60_measure_multiroom_defaults(fs, &room);
    room.base.ir_seconds = 0.3;
    room.source_count = kSources;
    room.seat_count = kSeats;
    room.source_delay_seconds[1] = 0.0004;
    room.source_delay_seconds[2] = 0.0031;
    for (uint32_t k = 0; k < kSeats; ++k) room.seat_delay_seconds[k] = 0.0005 * k;
    room.modal_variation = 0.25;
    uint64_t frames = 0;
    if (n60_measure_multiroom_ir_length(&room, &frames) != N60_MEASURE_OK) return 2;

    n60_xover_cascade mainHp{}, subLp{};
    const n60_xover_spec mainSpec{sizeof(n60_xover_spec), N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, 70.0};
    const n60_xover_spec subSpec{sizeof(n60_xover_spec), N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, 200.0};
    if (n60_xover_design(&mainSpec, 1, fs, &mainHp) != 0 || n60_xover_design(&subSpec, 0, fs, &subLp) != 0) return 2;

    std::vector<std::vector<float>> irs(kSources * kSeats, std::vector<float>(frames));
    std::vector<n60_correct_seat_ir> seats(kSources * kSeats);
    for (uint32_t s = 0; s < kSources; ++s) {
        for (uint32_t k = 0; k < kSeats; ++k) {
            std::vector<float> &ir = irs[s * kSeats + k];
            uint64_t got = 0;
            if (n60_measure_multiroom_ir(&room, s, k, ir.data(), frames, &got) != N60_MEASURE_OK) return 2;
            std::vector<double> x(ir.begin(), ir.end());
            filterInPlace(s < 2 ? mainHp : subLp, x);
            for (uint64_t i = 0; i < frames; ++i) ir[i] = static_cast<float>(x[i]);
            seats[s * kSeats + k] = n60_correct_seat_ir{ir.data(), frames, n60_measure_multiroom_arrival_frames(&room, s, k), 1.0};
        }
    }
    std::vector<n60_correct_bass_channel> channels(kSources);
    for (uint32_t s = 0; s < kSources; ++s) {
        n60_correct_bass_channel_defaults(s < 2 ? N60_CORRECT_BASS_ROLE_MAIN : N60_CORRECT_BASS_ROLE_SUB, &channels[s]);
    }
    n60_correct_problem problem{};
    problem.struct_size = sizeof(problem);
    problem.sample_rate = fs;
    problem.channel_count = kSources;
    problem.seat_count = kSeats;
    problem.irs = seats.data();
    n60_correct_bass_params params{};
    n60_correct_bass_defaults(channels.data(), &params);
    params.timing_tier = N60_CORRECT_TIMING_ACOUSTIC;

    static n60_correct_bass_suggestion suggestion;
    suggestion = n60_correct_bass_suggestion{};
    const int32_t status = n60_correct_bass_suggest(&problem, &params, &suggestion);

    // Brute force over the same lattice, through the public optimiser.
    std::vector<double> storage(static_cast<size_t>(kSources) * N60_CORRECT_GRID_POINTS * 2);
    std::vector<n60_correct_design_grid> grids(kSources);
    for (uint32_t n = 0; n < kSources; ++n) {
        grids[n].correction_db = storage.data() + static_cast<size_t>(n) * N60_CORRECT_GRID_POINTS * 2;
        grids[n].correction_phase_rad = grids[n].correction_db + N60_CORRECT_GRID_POINTS;
    }
    double maxDiff = 0.0, best = 1e300, lowest = 0.0, highest = 0.0;
    std::vector<double> scores;
    for (uint32_t i = 0; i < suggestion.candidate_count; ++i) {
        const double fc = suggestion.candidates[i].crossover_hz;
        int32_t st = 0;
        const double sc = score(problem, params, fc, grids, st);
        if (st != N60_CORRECT_OK) return 3;
        scores.push_back(sc);
        maxDiff = std::max(maxDiff, std::fabs(sc - suggestion.candidates[i].score_db));
        best = std::min(best, sc);
        lowest = i == 0 ? fc : std::min(lowest, fc);
        highest = std::max(highest, fc);
    }
    double brute = 0.0, distance = 1e300;
    for (uint32_t i = 0; i < suggestion.candidate_count; ++i) {
        const double fc = suggestion.candidates[i].crossover_hz;
        if (scores[i] <= best + N60_CORRECT_SUGGEST_TIE_DB && std::fabs(std::log2(fc / 80.0)) < distance) {
            distance = std::fabs(std::log2(fc / 80.0));
            brute = fc;
        }
    }
    std::printf("case %.0f %d %u %.4f %.4f %.4f %.4f %u %.4f %.4f %.3g %.4f %.4f\n", fs, status, suggestion.reason,
                suggestion.mains_limit_hz, suggestion.sub_limit_hz, suggestion.range_low_hz, suggestion.range_high_hz,
                suggestion.candidate_count, suggestion.suggested_hz, brute, maxDiff, lowest, highest);
    return 0;
}

static int multiWay(double fs) {
    struct Curve {
        std::vector<double> f, db;
    } woofer, tweeter;
    n60_xover_cascade wooferHp{}, wooferLp{}, tweeterHp{};
    const n60_xover_spec a{sizeof(n60_xover_spec), N60_XOVER_FAMILY_BUTTERWORTH, 2, 40.0};
    const n60_xover_spec b{sizeof(n60_xover_spec), N60_XOVER_FAMILY_BUTTERWORTH, 2, 6000.0};
    const n60_xover_spec c{sizeof(n60_xover_spec), N60_XOVER_FAMILY_BUTTERWORTH, 2, 1200.0};
    if (n60_xover_design(&a, 1, fs, &wooferHp) != 0 || n60_xover_design(&b, 0, fs, &wooferLp) != 0 ||
        n60_xover_design(&c, 1, fs, &tweeterHp) != 0) {
        return 2;
    }
    for (double f = 20.0; f <= std::min(20000.0, 0.45 * fs); f *= std::exp2(1.0 / 24.0)) {
        woofer.f.push_back(f);
        woofer.db.push_back(88.0 + 10.0 * std::log10(cascadePower(wooferHp, f, fs) * cascadePower(wooferLp, f, fs)));
        tweeter.f.push_back(f);
        tweeter.db.push_back(92.0 + 10.0 * std::log10(cascadePower(tweeterHp, f, fs)));
    }
    n60_correct_way_response ways[2]{};
    ways[0].frequencies_hz = woofer.f.data();
    ways[0].level_db = woofer.db.data();
    ways[0].points = static_cast<uint32_t>(woofer.f.size());
    ways[1].frequencies_hz = tweeter.f.data();
    ways[1].level_db = tweeter.db.data();
    ways[1].points = static_cast<uint32_t>(tweeter.f.size());
    n60_correct_way_params params{};
    n60_correct_way_defaults(ways, 2, &params);
    static n60_correct_way_suggestion suggestion;
    suggestion = n60_correct_way_suggestion{};
    const int32_t status = n60_correct_way_suggest(&params, &suggestion);
    const n60_correct_way_boundary &bd = suggestion.boundaries[0];
    std::printf("way %.0f %d %u %.4f %.4f %.4f %.4f %.4f\n", fs, status, bd.reason, suggestion.usable_high_hz[0],
                suggestion.usable_low_hz[1], bd.range_low_hz, bd.range_high_hz, bd.suggested_hz);
    return 0;
}

int main() {
    for (double fs : kRates) {
        if (int code = mainsSub(fs)) return code;
        if (int code = multiWay(fs)) return code;
    }
    return 0;
}
