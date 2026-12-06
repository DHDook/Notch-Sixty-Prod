// E38 S4: timing-only room correction, acoustic reference-lab probe (multiroom, eight standard rates).
//
// For each rate the probe builds the multiroom reference room with three seats (seat 0 the main seat, two allpass
// sections at 60 and 120 Hz for a known excess phase, modal variation between seats), designs the channel in
// N60_CORRECT_MODE_EXCESS_PHASE_ONLY and synthesises it at the Music 50 ms budget and tap count. It then measures the
// taps independently: the largest |20 log10 |H(f)|| by direct DFT at 1/48-octave points from 20 Hz to
// min(20 kHz, 0.45 fs), and, for every seat, the RMS excess group delay from 30 to 500 Hz before and after the filter.
// Before: the seat's excess phase (n60_correct_seat_excess_phase). After: that phase plus the taps' own phase by direct
// DFT less the declared latency, since a linear filter adds its phase. (Windowing the convolved IR instead would cut
// the filter's anticipatory part, which reaches up to the 50 ms budget before the main tap.) One line per rate:
//   case <rate> <status> <declared> <core_dev_db> <probe_dev_db> <before_ms seat0..2> <after_ms seat0..2>
// The Python driver holds the limits.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/correct.h"
#include "n60/measure.h"


static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
static const uint32_t kSeats = 3;

static void dft(const std::vector<float> &taps, double hz, double fs, double &re, double &im) {
    const double w = 2.0 * kPi * hz / fs;
    re = 0;
    im = 0;
    for (size_t n = 0; n < taps.size(); ++n) {
        re += double(taps[n]) * std::cos(w * double(n));
        im -= double(taps[n]) * std::sin(w * double(n));
    }
}

static double magnitudeDb(const std::vector<float> &taps, double hz, double fs) {
    double re, im;
    dft(taps, hz, fs, re, im);
    return 10.0 * std::log10(re * re + im * im);
}

// Phase of the taps at hz with the declared latency removed.
static double tapPhase(const std::vector<float> &taps, double hz, double fs, uint32_t latency) {
    double re, im;
    dft(taps, hz, fs, re, im);
    return std::atan2(im, re) + 2.0 * kPi * hz * double(latency) / fs;
}

// RMS excess group delay (seconds) from 30 to 500 Hz of one seat IR, plus `extra` phase on the grid when given.
static double excessGroupDelayRms(const n60_correct_seat_ir &seat, double fs, const n60_correct_design_params &dp,
                                  const std::vector<double> &grid, const std::vector<double> *extra) {
    n60_correct_problem pr{};
    pr.struct_size = sizeof(pr);
    pr.sample_rate = fs;
    pr.channel_count = 1;
    pr.seat_count = 1;
    pr.main_seat = 0;
    pr.irs = &seat;
    std::vector<double> phase(N60_CORRECT_GRID_POINTS);
    if (n60_correct_seat_excess_phase(&pr, 0, 0, &dp, phase.data(), N60_CORRECT_GRID_POINTS) != 0) return 1e9;
    if (extra != nullptr)
        for (size_t i = 0; i < phase.size(); ++i) phase[i] += (*extra)[i];
    double sum = 0;
    int count = 0;
    for (size_t i = 1; i + 1 < grid.size(); ++i) {
        if (grid[i] < 30.0 || grid[i] > 500.0) continue;
        double d = phase[i + 1] - phase[i - 1];  // the phase is smooth: remove any 2 pi wrap
        d -= 2.0 * kPi * std::round(d / (2.0 * kPi));
        const double gd = -d / (2.0 * kPi * (grid[i + 1] - grid[i - 1]));
        sum += gd * gd;
        ++count;
    }
    return count ? std::sqrt(sum / count) : 1e9;
}

int main() {
    std::vector<double> grid(N60_CORRECT_GRID_POINTS);
    n60_correct_grid_frequencies(grid.data(), N60_CORRECT_GRID_POINTS);
    for (double fs : kRates) {
        n60_measure_multiroom_params room{};
        n60_measure_multiroom_defaults(fs, &room);
        room.base.ir_seconds = 0.6;
        room.seat_count = kSeats;
        for (uint32_t k = 0; k < kSeats; ++k) room.seat_delay_seconds[k] = 0.00035 * k;
        room.modal_variation = 0.25;
        room.allpass_count = 2;
        room.allpass_f0_hz[0] = 60.0;
        room.allpass_q[0] = 1.5;
        room.allpass_f0_hz[1] = 120.0;
        room.allpass_q[1] = 2.0;
        uint64_t frames = 0, got = 0;
        n60_measure_multiroom_ir_length(&room, &frames);
        std::vector<std::vector<float>> irs(kSeats, std::vector<float>(frames));
        std::vector<n60_correct_seat_ir> seats(kSeats);
        for (uint32_t k = 0; k < kSeats; ++k) {
            if (n60_measure_multiroom_ir(&room, 0, k, irs[k].data(), frames, &got) != N60_MEASURE_OK) return 2;
            seats[k].ir = irs[k].data();
            seats[k].frames = frames;
            seats[k].arrival_frames = n60_measure_multiroom_arrival_frames(&room, 0, k);
            seats[k].weight = k == 0 ? 2.0 : 1.0;
        }
        n60_correct_problem problem{};
        problem.struct_size = sizeof(problem);
        problem.sample_rate = fs;
        problem.channel_count = 1;
        problem.seat_count = kSeats;
        problem.main_seat = 0;
        problem.irs = seats.data();

        n60_correct_design_params dp{};
        n60_correct_design_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, &dp);
        double budget = 0;
        n60_correct_latency_mode(N60_CORRECT_LATENCY_MUSIC_50MS, nullptr, &budget);
        const uint32_t tapCount = n60_correct_latency_mode_tap_count(N60_CORRECT_LATENCY_MUSIC_50MS, fs);
        n60_correct_synth_params sp{};
        n60_correct_synth_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, fs, tapCount, budget, &sp);
        sp.correction_low_hz = dp.correction_low_hz;
        sp.correction_high_hz = dp.correction_high_hz;
        std::vector<float> taps(tapCount);
        n60_correct_channel_report report{};
        const int32_t status = n60_correct_design_channel_taps(&problem, 0, &dp, &sp, taps.data(), taps.size(), &report);

        double worst = 0;
        const double top = std::min(20000.0, 0.45 * fs);
        for (double hz = 20.0; hz <= top * (1.0 + 1e-9); hz *= std::pow(2.0, 1.0 / 48.0))
            worst = std::max(worst, std::fabs(magnitudeDb(taps, hz, fs)));
        worst = std::max(worst, std::fabs(magnitudeDb(taps, top, fs)));

        n60_correct_design_params mixed{};
        n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &mixed);
        std::vector<double> filterPhase(grid.size(), 0.0);
        for (size_t i = 0; i < grid.size(); ++i)
            if (grid[i] <= 600.0) filterPhase[i] = tapPhase(taps, grid[i], fs, report.synth.declared_latency_frames);
        double before[kSeats], after[kSeats];
        for (uint32_t k = 0; k < kSeats; ++k) {
            before[k] = excessGroupDelayRms(seats[k], fs, mixed, grid, nullptr);
            after[k] = excessGroupDelayRms(seats[k], fs, mixed, grid, &filterPhase);
        }
        std::printf("case %.0f %d %u %.6f %.6f", fs, int(status), report.synth.declared_latency_frames,
                    report.synth.allpass_deviation_db, worst);
        for (uint32_t k = 0; k < kSeats; ++k) std::printf(" %.6f", before[k] * 1e3);
        for (uint32_t k = 0; k < kSeats; ++k) std::printf(" %.6f", after[k] * 1e3);
        std::printf("\n");
        std::fflush(stdout);
    }
    return 0;
}
