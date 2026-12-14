// E10 S1: room-correction design core through its C ABI at the eight standard rates: minimum-phase
// synthesis, multi-seat FDW design, excess-phase extraction, declared latency and the pre-ringing audit.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "measure/offline_fft.hpp"
#include "n60/correct.h"
#include "n60/measure.h"

using n60::fft::offline::Cplx;
static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
static bool verbose = false;

namespace {

struct Room {
    double fs = 0;
    n60_measure_multiroom_params params{};
    std::vector<std::vector<float>> irs;  // channel-major: channel * seats + seat
    std::vector<n60_correct_seat_ir> seats;
    n60_correct_problem problem{};
    uint32_t channels = 0;
};

// Two allpass sections give the known excess phase; modes and reflections shape the magnitude.
static void buildRoom(Room &room, double fs, uint32_t seatCount, uint32_t channels = 1) {
    room.fs = fs;
    n60_measure_multiroom_defaults(fs, &room.params);
    room.params.base.ir_seconds = 0.6;
    room.params.source_count = channels;
    room.params.seat_count = seatCount;
    for (uint32_t s = 0; s < channels; ++s) room.params.source_delay_seconds[s] = 0.0004 * s;
    for (uint32_t k = 0; k < seatCount; ++k) room.params.seat_delay_seconds[k] = 0.00035 * k;
    room.params.modal_variation = 0.25;
    room.params.allpass_count = 2;
    room.params.allpass_f0_hz[0] = 60.0;
    room.params.allpass_q[0] = 1.5;
    room.params.allpass_f0_hz[1] = 120.0;
    room.params.allpass_q[1] = 2.0;
    room.channels = channels;
    room.irs.clear();
    room.seats.clear();
    uint64_t frames = 0;
    n60_measure_multiroom_ir_length(&room.params, &frames);
    room.irs.resize(static_cast<size_t>(channels) * seatCount);
    for (uint32_t c = 0; c < channels; ++c) {
        for (uint32_t k = 0; k < seatCount; ++k) {
            std::vector<float> &ir = room.irs[static_cast<size_t>(c) * seatCount + k];
            ir.assign(frames, 0.0f);
            uint64_t count = 0;
            CHECK(n60_measure_multiroom_ir(&room.params, c, k, ir.data(), frames, &count) == 0, "room ir");
        }
    }
    for (uint32_t c = 0; c < channels; ++c) {
        for (uint32_t k = 0; k < seatCount; ++k) {
            n60_correct_seat_ir s{};
            s.ir = room.irs[static_cast<size_t>(c) * seatCount + k].data();
            s.frames = frames;
            s.arrival_frames = n60_measure_multiroom_arrival_frames(&room.params, c, k);
            s.weight = 1.0;
            room.seats.push_back(s);
        }
    }
    room.problem.struct_size = sizeof(n60_correct_problem);
    room.problem.sample_rate = fs;
    room.problem.channel_count = channels;
    room.problem.seat_count = seatCount;
    room.problem.main_seat = 0;
    room.problem.irs = room.seats.data();
}

struct GridBuffers {
    std::vector<double> db, phase, coherence, measured, spread, boost;
    n60_correct_design_grid grid{};
    GridBuffers() : db(N60_CORRECT_GRID_POINTS), phase(N60_CORRECT_GRID_POINTS), coherence(N60_CORRECT_GRID_POINTS),
                    measured(N60_CORRECT_GRID_POINTS), spread(N60_CORRECT_GRID_POINTS), boost(N60_CORRECT_GRID_POINTS) {
        grid.correction_db = db.data();
        grid.correction_phase_rad = phase.data();
        grid.coherence = coherence.data();
        grid.measured_db = measured.data();
        grid.seat_spread_db = spread.data();
        grid.boost_limit_db = boost.data();
    }
};

static std::vector<double> gridFrequencies() {
    std::vector<double> f(N60_CORRECT_GRID_POINTS);
    CHECK(n60_correct_grid_frequencies(f.data(), N60_CORRECT_GRID_POINTS) == 0, "grid frequencies");
    return f;
}

// Magnitude (dB) of the taps at a frequency by direct DFT.
static double tapsDb(const std::vector<float> &taps, double hz, double fs) {
    double re = 0, im = 0;
    const double w = 2.0 * kPi * hz / fs;
    for (size_t n = 0; n < taps.size(); ++n) {
        re += taps[n] * std::cos(w * static_cast<double>(n));
        im -= taps[n] * std::sin(w * static_cast<double>(n));
    }
    return 20.0 * std::log10(std::max(1e-12, std::hypot(re, im)));
}

// Group delay (seconds) of a phase curve on the log grid, by central difference in angular frequency.
static std::vector<double> groupDelay(const std::vector<double> &f, const std::vector<double> &phase) {
    std::vector<double> gd(f.size(), 0.0);
    for (size_t i = 1; i + 1 < f.size(); ++i) {
        double d = phase[i + 1] - phase[i - 1];  // the phase is smooth: remove any 2 pi wrap
        d -= 2.0 * kPi * std::round(d / (2.0 * kPi));
        gd[i] = -d / (2.0 * kPi * (f[i + 1] - f[i - 1]));
    }
    return gd;
}

static void testBasics() {
    CHECK(n60_correct_abi_version() == N60_CORRECT_ABI_VERSION, "abi version");
    CHECK(n60_correct_grid_size() == N60_CORRECT_GRID_POINTS, "grid size");
    const std::vector<double> f = gridFrequencies();
    CHECK(std::fabs(f.front() - 20.0) < 1e-9, "grid start %g", f.front());
    CHECK(f.back() > 19800.0 && f.back() < 20000.0, "grid end %g", f.back());
    CHECK(std::fabs(f[48] / f[0] - 2.0) < 1e-9, "48 points per octave");
    n60_correct_synth_params sp{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_MIN_PHASE, 48000, 4096, 0.0, &sp);
    CHECK(sp.struct_size == sizeof(sp) && sp.tail_taper_fraction == 0.10, "synth defaults");
    float taps[16] = {};
    CHECK(n60_correct_synthesize(nullptr, nullptr, taps, 16, nullptr) == N60_CORRECT_ERR_ARGUMENT, "null args");
    GridBuffers g;
    CHECK(n60_correct_synthesize(&sp, &g.grid, taps, 16, nullptr) == N60_CORRECT_ERR_CAPACITY, "capacity");
}

// The minimum-phase synthesis follows its curve and is causal and compact at every rate.
static void testMinimumPhase(double fs) {
    n60_correct_minphase_params p{};
    const uint32_t tapCount = static_cast<uint32_t>(std::llround(8192.0 * fs / 48000.0));  // same time span
    n60_correct_minphase_defaults(fs, tapCount, &p);
    const double freqs[] = {20, 60, 100, 200, 1000, 4000, 12000, 20000};
    const double gains[] = {0, 4, 6, -3, -6, 2, 0, 0};
    std::vector<float> taps(tapCount);
    CHECK(n60_correct_minphase_synthesize(&p, freqs, gains, 8, taps.data(), taps.size()) == 0, "minphase synth %g", fs);
    // The curve is interpolated linearly in log frequency; compare at the nodes that are clear of
    // the band edges.
    for (int i = 2; i <= 5; ++i) {
        const double got = tapsDb(taps, freqs[i], fs);
        CHECK(std::fabs(got - gains[i]) < 0.15, "minphase %g Hz at %g: got %g want %g", freqs[i], fs, got, gains[i]);
    }
    double head = 0, total = 0;
    for (size_t n = 0; n < taps.size(); ++n) {
        const double e = static_cast<double>(taps[n]) * taps[n];
        total += e;
        if (n < taps.size() / 4) head += e;
    }
    CHECK(head > 0.99 * total, "minimum phase is compact at %g: %g", fs, head / total);
}

// One seat with a known excess phase: the design reduces the 30..300 Hz excess group delay.
static void testMixedPhase(double fs, uint32_t seats) {
    Room room;
    buildRoom(room, fs, seats);
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &dp);
    GridBuffers g;
    const int32_t status = n60_correct_design_channel(&room.problem, 0, &dp, &g.grid);
    CHECK(status == 0, "design %g: %d", fs, status);
    if (status != 0) return;
    const std::vector<double> f = gridFrequencies();

    std::vector<double> excess(N60_CORRECT_GRID_POINTS);
    CHECK(n60_correct_seat_excess_phase(&room.problem, 0, 0, &dp, excess.data(), N60_CORRECT_GRID_POINTS) == 0, "excess phase");
    std::vector<double> residual(N60_CORRECT_GRID_POINTS);
    for (size_t i = 0; i < residual.size(); ++i) residual[i] = excess[i] + g.phase[i];
    const std::vector<double> before = groupDelay(f, excess);
    const std::vector<double> after = groupDelay(f, residual);
    double sumBefore = 0, sumAfter = 0;
    int count = 0;
    for (size_t i = 0; i < f.size(); ++i) {
        if (f[i] < 30.0 || f[i] > 300.0) continue;
        sumBefore += before[i] * before[i];
        sumAfter += after[i] * after[i];
        ++count;
    }
    const double rmsBefore = std::sqrt(sumBefore / count), rmsAfter = std::sqrt(sumAfter / count);
    if (verbose) std::printf("  %g: excess gd rms %.3f ms -> %.3f ms\n", fs, rmsBefore * 1e3, rmsAfter * 1e3);
    CHECK(rmsBefore > 0.004, "test room has excess group delay at %g: %g", fs, rmsBefore);
    CHECK(rmsAfter < 0.30 * rmsBefore, "excess group delay falls >= 70%% at %g: %g -> %g ms", fs, rmsBefore * 1e3, rmsAfter * 1e3);

    // Magnitude: the correction on the grid brings the design response to the (flat) target. The
    // level reference is the 500 Hz to 2 kHz mean, which the design leaves at the measured level.
    double reference = 0;
    int referenceCount = 0;
    for (size_t i = 0; i < f.size(); ++i) {
        if (f[i] >= 500.0 && f[i] <= 2000.0) { reference += g.measured[i] + g.db[i]; ++referenceCount; }
    }
    reference /= referenceCount;
    int checked = 0;
    double worst = 0, worstHz = 0;
    for (size_t i = 0; i < f.size(); ++i) {
        if (f[i] < 30.0 || f[i] > 10000.0) continue;
        const bool clamped = g.db[i] >= g.boost[i] - 1e-9 || g.db[i] <= -dp.max_cut_db + 1e-9;
        if (clamped) continue;
        const double residualDb = g.measured[i] + g.db[i] - reference;
        if (std::fabs(residualDb) > worst) { worst = std::fabs(residualDb); worstHz = f[i]; }
        ++checked;
    }
    if (verbose) std::printf("  %g: worst magnitude error %.3f dB at %g Hz\n", fs, worst, worstHz);
    CHECK(worst < 0.5, "magnitude within 0.5 dB at %g: worst %g dB at %g Hz", fs, worst, worstHz);
    CHECK(checked > 100, "enough unclamped points: %d", checked);
}

static void testSynthesisAndAudit(double fs) {
    Room room;
    buildRoom(room, fs, 3);
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &dp);
    const double latency = 0.05;
    const uint32_t tapCount = static_cast<uint32_t>(fs * 0.25);
    n60_correct_synth_params sp{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_MIXED_PHASE, fs, tapCount, latency, &sp);
    std::vector<float> taps(tapCount);
    n60_correct_channel_report report{};
    const int32_t status = n60_correct_design_channel_taps(&room.problem, 0, &dp, &sp, taps.data(), taps.size(), &report);
    CHECK(status == 0, "channel taps %g: %d (failed bands %u)", fs, status, report.prering.failed_count);
    CHECK(report.synth.declared_latency_frames == static_cast<uint32_t>(std::llround(latency * fs)),
          "declared latency %u", report.synth.declared_latency_frames);
    CHECK(report.prering.band_count > 15, "audit evaluated bands: %u", report.prering.band_count);
    if (verbose) {
        for (uint32_t b = 0; b < report.prering.band_count; ++b) {
            const n60_correct_prering_band &band = report.prering.bands[b];
            if (band.failed) std::printf("    band %.0f Hz level %.1f dB margin %.1f dB window %.1f ms\n", band.centre_hz, band.level_db, band.margin_db, band.window_seconds * 1e3);
        }
        std::printf("  %g: peak gain %.2f dB, audit bands %u failed %u\n", fs, report.synth.peak_gain_db, report.prering.band_count, report.prering.failed_count);
    }

    // Repeat runs are bit-identical.
    std::vector<float> again(tapCount);
    n60_correct_channel_report report2{};
    CHECK(n60_correct_design_channel_taps(&room.problem, 0, &dp, &sp, again.data(), again.size(), &report2) == 0, "repeat");
    CHECK(std::memcmp(taps.data(), again.data(), taps.size() * sizeof(float)) == 0, "bit-identical taps at %g", fs);

    // The main peak of the filter sits at L (the delayed excess-phase-corrected response).
    size_t peak = 0;
    for (size_t n = 1; n < taps.size(); ++n) if (std::fabs(taps[n]) > std::fabs(taps[peak])) peak = n;
    CHECK(peak >= static_cast<size_t>(report.synth.declared_latency_frames) / 2 && peak < tapCount / 2, "peak position %zu at %g", peak, fs);

    // A deliberately over-long design: the main response at L plus a strong copy 20 ms earlier is
    // pre-ringing in every band, and the audit must fail them.
    {
        std::vector<float> bad(tapCount, 0.0f);
        const size_t at = static_cast<size_t>(std::llround(0.05 * fs));
        bad[at] = 1.0f;
        bad[at - static_cast<size_t>(std::llround(0.02 * fs))] = 0.5f;
        n60_correct_prering_report audit{};
        CHECK(n60_correct_audit_prering(&room.seats[0], fs, bad.data(), tapCount, 20.0, 20000.0, &audit) == 0, "audit call");
        CHECK(audit.failed_count >= 15,
              "pre-echo fails the audit in most bands at %g: %u of %u", fs, audit.failed_count, audit.band_count);
        // Bands whose period is far longer than 20 ms (below 50 Hz) cannot see it as pre-ringing.
        std::vector<float> clean(tapCount, 0.0f);
        clean[at] = 1.0f;
        CHECK(n60_correct_audit_prering(&room.seats[0], fs, clean.data(), tapCount, 20.0, 20000.0, &audit) == 0, "audit call");
        CHECK(audit.failed_count == 0 && audit.band_count > 15, "a clean delayed impulse passes at %g: %u failed", fs, audit.failed_count);
    }

    // A budget far shorter than the excess-phase response needs. The taper
    // that fits it to the budget leaves pre-ringing, and the audit must say so.
    n60_correct_synth_params shortSp = sp;
    shortSp.latency_seconds = 0.004;
    n60_correct_channel_report bad{};
    std::vector<float> shortTaps(tapCount);
    const int32_t blocked = n60_correct_design_channel_taps(&room.problem, 0, &dp, &shortSp, shortTaps.data(), shortTaps.size(), &bad);
    if (verbose) std::printf("  %g: short budget status %d failed %u\n", fs, blocked, bad.prering.failed_count);
    CHECK(blocked == N60_CORRECT_ERR_PRERINGING, "audit fires on over-long design at %g: %d", fs, blocked);
    CHECK(bad.prering.failed_count > 0 && bad.prering.first_failed_band >= 0, "failed band reported");
    CHECK(bad.synth.declared_latency_frames == static_cast<uint32_t>(std::llround(0.004 * fs)), "declared latency (short)");
}

static void testReferenceRoom(double fs) {
    Room room;
    buildRoom(room, fs, 3, 2);
    // Allpass phase and group delay agree: group delay is minus the phase slope.
    const double f0 = 120.0, h = 0.01;
    const double numeric = -(n60_measure_multiroom_allpass_phase(&room.params, f0 + h) -
                             n60_measure_multiroom_allpass_phase(&room.params, f0 - h)) / (2.0 * kPi * 2.0 * h);
    const double analytic = n60_measure_multiroom_allpass_group_delay(&room.params, f0);
    CHECK(std::fabs(numeric - analytic) < 1e-4 * analytic + 1e-7, "allpass group delay %g vs %g", numeric, analytic);
    const std::vector<float> &a = room.irs[0], &b = room.irs[1];
    double diff = 0, energy = 0;
    for (size_t i = 0; i < a.size(); ++i) { diff += (a[i] - b[i]) * (a[i] - b[i]); energy += a[i] * a[i]; }
    CHECK(diff > 1e-4 * energy, "seats differ at %g", fs);
    // Seeded and repeatable; the channels (sources) differ in delay.
    std::vector<float> again(a.size());
    uint64_t count = 0;
    CHECK(n60_measure_multiroom_ir(&room.params, 0, 0, again.data(), again.size(), &count) == 0 &&
          std::memcmp(again.data(), a.data(), a.size() * sizeof(float)) == 0, "room is repeatable at %g", fs);
    CHECK(n60_measure_multiroom_arrival_frames(&room.params, 1, 0) > n60_measure_multiroom_arrival_frames(&room.params, 0, 0), "source delay");
    // Two channels design independently, deterministically.
    GridBuffers g0, g1;
    n60_correct_design_params dp;
    n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &dp);
    CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &g0.grid) == 0 && n60_correct_design_channel(&room.problem, 1, &dp, &g1.grid) == 0, "two channels");
    CHECK(n60_correct_design_channel(&room.problem, 2, &dp, &g1.grid) == N60_CORRECT_ERR_ARGUMENT, "channel out of range");
}

static void testMinimumPhaseMode(double fs) {
    Room room;
    buildRoom(room, fs, 2);
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_MIN_PHASE, &dp);
    GridBuffers g;
    CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &g.grid) == 0, "min-phase design");
    for (double v : g.phase) CHECK(v == 0.0, "no phase correction in minimum-phase mode");
    n60_correct_synth_params sp{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_MIN_PHASE, fs, 8192, 0.0, &sp);
    std::vector<float> taps(8192);
    n60_correct_channel_report report{};
    CHECK(n60_correct_design_channel_taps(&room.problem, 0, &dp, &sp, taps.data(), taps.size(), &report) == 0, "min-phase taps");
    CHECK(report.synth.declared_latency_frames == 0, "minimum-phase latency is zero");
    CHECK(report.prering.band_count == 0, "audit skipped in minimum-phase mode");
}

// ---- E10 S2: coherence gating, weighting and latency modes ----

static double rmsGroupDelay(const std::vector<double> &f, const std::vector<double> &phase, const std::vector<char> *mask,
                            double lowHz, double highHz) {
    const std::vector<double> gd = groupDelay(f, phase);
    double sum = 0;
    int n = 0;
    for (size_t i = 0; i < f.size(); ++i) {
        if (f[i] < lowHz || f[i] > highHz) continue;
        if (mask != nullptr && !(*mask)[i]) continue;
        sum += gd[i] * gd[i];
        ++n;
    }
    return n > 0 ? std::sqrt(sum / n) : 0.0;
}

// Seats 1..5 get their own extra allpass section near 150 to 250 Hz, so the seats disagree about
// the excess phase there while still agreeing below it.
static void divergeSeats(Room &room) {
    for (uint32_t s = 1; s < room.problem.seat_count; ++s) {
        const double f0 = 140.0 + 22.0 * s, q = 3.0 + 0.4 * s;
        const double w0 = 2 * kPi * f0 / room.fs, alpha = std::sin(w0) / (2 * q), c = std::cos(w0);
        const double a0 = 1 + alpha, b0 = (1 - alpha) / a0, b1 = -2 * c / a0, b2 = 1.0, a1 = -2 * c / a0, a2 = (1 - alpha) / a0;
        std::vector<float> &ir = room.irs[s];
        double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
        for (float &v : ir) {
            const double x = v, y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
            x2 = x1; x1 = x; y2 = y1; y1 = y;
            v = static_cast<float>(y);
        }
    }
}

static void testSixSeats(double fs) {
    Room room;
    buildRoom(room, fs, 6);
    divergeSeats(room);
    const std::vector<double> f = gridFrequencies();
    n60_correct_design_params mixed{}, minimum{};
    n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &mixed);
    n60_correct_design_defaults(N60_CORRECT_MODE_MIN_PHASE, &minimum);
    GridBuffers gm, gn;
    CHECK(n60_correct_design_channel(&room.problem, 0, &mixed, &gm.grid) == 0, "six-seat mixed design");
    CHECK(n60_correct_design_channel(&room.problem, 0, &minimum, &gn.grid) == 0, "six-seat minimum design");

    // The magnitude path is the same in both modes (incoherent bins match minimum phase within 0.1 dB).
    double worstMag = 0;
    for (size_t i = 0; i < f.size(); ++i) worstMag = std::max(worstMag, std::fabs(gm.db[i] - gn.db[i]));
    CHECK(worstMag < 0.1, "mixed magnitude matches minimum phase at %g: %g dB", fs, worstMag);

    // Coherent bins are corrected; incoherent bins get g = 0, so the phase correction has no group delay there.
    const std::vector<double> gdPhase = groupDelay(f, gm.phase);
    std::vector<char> coherent(f.size(), 0), incoherent(f.size(), 0);
    int coherentCount = 0, incoherentCount = 0;
    for (size_t i = 1; i + 1 < f.size(); ++i) {
        if (f[i] > 300.0 || f[i] < 30.0) continue;
        if (gm.coherence[i] >= 0.8 && gm.coherence[i - 1] >= 0.8 && gm.coherence[i + 1] >= 0.8) { coherent[i] = 1; ++coherentCount; }
        if (gm.coherence[i] < 0.6 && gm.coherence[i - 1] < 0.6 && gm.coherence[i + 1] < 0.6) {
            incoherent[i] = 1;
            ++incoherentCount;
            CHECK(std::fabs(gdPhase[i]) < 1e-9, "no group delay correction where incoherent at %g Hz: %g", f[i], gdPhase[i]);
        }
    }
    CHECK(incoherentCount > 5, "six-seat room has incoherent bins at %g: %d", fs, incoherentCount);
    CHECK(coherentCount > 20, "six-seat room has coherent bins at %g: %d", fs, coherentCount);
    if (verbose) std::printf("  %g: coherent bins %d incoherent bins %d\n", fs, coherentCount, incoherentCount);
    // Coherent bins: the mean excess group delay of the seats falls.
    double before = 0, after = 0;
    for (uint32_t s = 0; s < 6; ++s) {
        std::vector<double> excess(N60_CORRECT_GRID_POINTS), residual(N60_CORRECT_GRID_POINTS);
        CHECK(n60_correct_seat_excess_phase(&room.problem, 0, s, &mixed, excess.data(), N60_CORRECT_GRID_POINTS) == 0, "excess");
        for (size_t i = 0; i < excess.size(); ++i) residual[i] = excess[i] + gm.phase[i];
        before += rmsGroupDelay(f, excess, &coherent, 30.0, 300.0);
        after += rmsGroupDelay(f, residual, &coherent, 30.0, 300.0);
    }
    CHECK(after < before, "coherent-bin excess group delay falls at %g: %g -> %g ms", fs, before / 6 * 1e3, after / 6 * 1e3);

    // Seats' overall excess group delay falls on average, and no seat's magnitude is worse than
    // minimum phase by more than 0.5 dB at 1/6 octave (predicted from the synthesised taps).
    const uint32_t tapCount = static_cast<uint32_t>(fs * 0.25);
    n60_correct_synth_params sm{}, sn{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_MIXED_PHASE, fs, tapCount, 0.05, &sm);
    n60_correct_synth_defaults(N60_CORRECT_MODE_MIN_PHASE, fs, tapCount, 0.0, &sn);
    std::vector<float> tm(tapCount), tn(tapCount);
    CHECK(n60_correct_synthesize(&sm, &gm.grid, tm.data(), tm.size(), nullptr) == 0, "mixed taps");
    CHECK(n60_correct_synthesize(&sn, &gn.grid, tn.data(), tn.size(), nullptr) == 0, "minimum taps");
    double meanAll = 0, meanAllAfter = 0, worstSeat = 0;
    for (uint32_t s = 0; s < 6; ++s) {
        std::vector<double> excess(N60_CORRECT_GRID_POINTS), residual(N60_CORRECT_GRID_POINTS);
        n60_correct_seat_excess_phase(&room.problem, 0, s, &mixed, excess.data(), N60_CORRECT_GRID_POINTS);
        for (size_t i = 0; i < excess.size(); ++i) residual[i] = excess[i] + gm.phase[i];
        meanAll += rmsGroupDelay(f, excess, nullptr, 30.0, 300.0);
        meanAllAfter += rmsGroupDelay(f, residual, nullptr, 30.0, 300.0);
        const std::vector<float> &ir = room.irs[s];
        for (double hz : {40.0, 63.0, 100.0, 160.0, 250.0, 400.0, 630.0, 1000.0, 2000.0, 4000.0, 8000.0}) {
            double pm = 0, pn = 0;
            for (int k = -3; k <= 3; ++k) {  // 1/6 octave power smoothing, seven points
                const double h = hz * std::exp2(k / 36.0);
                const double w = 2 * kPi * h / fs;
                double re = 0, im = 0;
                for (size_t n = 0; n < ir.size(); ++n) { re += ir[n] * std::cos(w * n); im -= ir[n] * std::sin(w * n); }
                const double seatMag2 = re * re + im * im;
                const double fm = std::pow(10.0, tapsDb(tm, h, fs) / 10.0), fn = std::pow(10.0, tapsDb(tn, h, fs) / 10.0);
                pm += seatMag2 * fm;
                pn += seatMag2 * fn;
            }
            worstSeat = std::max(worstSeat, 10.0 * std::log10(pm / pn));
        }
    }
    if (verbose) std::printf("  %g: mean excess gd %.3f -> %.3f ms, worst seat vs minimum %.3f dB\n", fs, meanAll / 6e-3, meanAllAfter / 6e-3, worstSeat);
    CHECK(meanAllAfter < meanAll, "mean excess group delay falls at %g: %g -> %g ms", fs, meanAll / 6 * 1e3, meanAllAfter / 6 * 1e3);
    CHECK(worstSeat < 0.5, "no seat worse than minimum phase by 0.5 dB at %g: %g", fs, worstSeat);

    // Per-seat contribution: in [-1, 1], and the default weights favour the main seat.
    std::vector<double> contribution(6), weights(6);
    CHECK(n60_correct_seat_coherence_contribution(&room.problem, 0, &mixed, contribution.data(), 6) == 0, "contribution");
    for (double c : contribution) CHECK(c >= -1.0 - 1e-9 && c <= 1.0 + 1e-9, "contribution range %g", c);
    CHECK(n60_correct_default_seat_weights(6, 2, weights.data(), 6) == 0 && weights[2] == 2.0 && weights[0] == 1.0, "default weights");
    CHECK(n60_correct_default_seat_weights(6, 2, weights.data(), 5) == N60_CORRECT_ERR_CAPACITY, "weights capacity");
}

// Raising one seat's weight moves the result toward that seat, monotonically.
static void testWeightMovesTowardSeat(double fs) {
    Room room;
    buildRoom(room, fs, 6);
    divergeSeats(room);
    const std::vector<double> f = gridFrequencies();
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &dp);
    std::vector<double> excess(N60_CORRECT_GRID_POINTS);
    CHECK(n60_correct_seat_excess_phase(&room.problem, 0, 5, &dp, excess.data(), N60_CORRECT_GRID_POINTS) == 0, "excess");
    double previous = 1e30;
    for (double weight : {0.5, 1.0, 2.0, 4.0, 8.0}) {
        room.seats[5].weight = weight;
        GridBuffers g;
        CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &g.grid) == 0, "weighted design");
        std::vector<double> residual(excess.size());
        for (size_t i = 0; i < excess.size(); ++i) residual[i] = excess[i] + g.phase[i];
        const double rms = rmsGroupDelay(f, residual, nullptr, 30.0, 300.0);
        if (verbose) std::printf("  %g: seat 5 weight %.1f residual excess gd %.4f ms\n", fs, weight, rms * 1e3);
        CHECK(rms <= previous + 1e-6, "raising a seat's weight moves toward it at %g: weight %g gives %g after %g", fs, weight, rms, previous);
        previous = rms;
    }
}

static void testLatencyModes(double fs) {
    Room room;
    buildRoom(room, fs, 3);
    CHECK(n60_correct_latency_mode(99, nullptr, nullptr) == N60_CORRECT_ERR_ARGUMENT, "unknown latency mode");
    const uint32_t modes[] = {N60_CORRECT_LATENCY_VIDEO, N60_CORRECT_LATENCY_MUSIC_20MS, N60_CORRECT_LATENCY_MUSIC_50MS, N60_CORRECT_LATENCY_MUSIC_100MS};
    const double budgets[] = {0.0, 0.020, 0.050, 0.100};
    for (int m = 0; m < 4; ++m) {
        uint32_t designMode = 99;
        double budget = -1;
        CHECK(n60_correct_latency_mode(modes[m], &designMode, &budget) == 0, "mode lookup");
        CHECK(budget == budgets[m] && designMode == (m == 0 ? N60_CORRECT_MODE_MIN_PHASE : N60_CORRECT_MODE_MIXED_PHASE), "mode %d resolved", m);
        const uint32_t taps = n60_correct_latency_mode_tap_count(modes[m], fs);
        CHECK(taps > budget * fs && taps <= N60_CORRECT_MAX_TAPS && taps % 64 == 0, "tap count %u at %g", taps, fs);
        n60_correct_design_params dp{};
        n60_correct_design_defaults(designMode, &dp);
        n60_correct_synth_params sp{};
        n60_correct_synth_defaults(designMode, fs, taps, budget, &sp);
        std::vector<float> out(taps);
        n60_correct_channel_report report{};
        const int32_t status = n60_correct_design_channel_taps(&room.problem, 0, &dp, &sp, out.data(), out.size(), &report);
        if (m > 0) {
            CHECK(status == 0, "music mode %d designs at %g: %d (failed %u)", m, fs, status, report.prering.failed_count);
            CHECK(report.synth.declared_latency_frames == static_cast<uint32_t>(std::llround(budget * fs)), "declared latency equals the budget");
            CHECK(report.synth.effective_latency_frames == report.synth.declared_latency_frames, "effective latency in music mode");
        } else {
            CHECK(status == 0, "video mode designs at %g: %d", fs, status);
            const double added = report.synth.effective_latency_frames / fs;
            if (verbose) std::printf("  %g: video mode latency %.3f ms\n", fs, added * 1e3);
            CHECK(added <= N60_CORRECT_VIDEO_MAX_LATENCY_SECONDS, "video mode adds <= 5 ms at %g: %g ms", fs, added * 1e3);
        }
    }
}

// E10 S8: the two-band realisation of a design matches the single-band synthesis of the same design (magnitude and phase)
// at every rate, within the stage's limits.
static void testTwoBand(double fs) {
    std::vector<double> db(N60_CORRECT_GRID_POINTS), phase(N60_CORRECT_GRID_POINTS), freq(N60_CORRECT_GRID_POINTS);
    n60_correct_grid_frequencies(freq.data(), N60_CORRECT_GRID_POINTS);
    for (uint32_t i = 0; i < N60_CORRECT_GRID_POINTS; ++i) {
        const double lf = std::log2(freq[i] / 1000.0);
        db[i] = 5.0 * std::exp(-0.5 * std::pow((std::log2(freq[i] / 60.0)) / 0.25, 2)) -
                4.0 * std::exp(-0.5 * std::pow((std::log2(freq[i] / 450.0)) / 0.3, 2)) +
                2.5 * std::exp(-0.5 * std::pow(lf / 0.8, 2)) - 3.0 * std::exp(-0.5 * std::pow((std::log2(freq[i] / 5000.0)) / 0.5, 2));
        phase[i] = 2.0 * std::atan(freq[i] / 80.0) - 0.8 * std::atan(freq[i] / 900.0);
    }
    n60_correct_design_grid grid{};
    grid.correction_db = db.data();
    grid.correction_phase_rad = phase.data();
    const uint32_t span = n60_correct_latency_mode_tap_count(N60_CORRECT_LATENCY_MUSIC_100MS, fs);
    n60_correct_synth_params sp{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_MIXED_PHASE, fs, span, 0.1, &sp);
    std::vector<float> single(span), fullTaps(32768), lowTaps(32768);
    n60_correct_synth_report sr{};
    CHECK(n60_correct_synthesize(&sp, &grid, single.data(), single.size(), &sr) == 0, "single-band at %g", fs);
    n60_correct_two_band_report tr{};
    const int32_t status = n60_correct_synthesize_two_band(&sp, &grid, fullTaps.data(), fullTaps.size(), lowTaps.data(), lowTaps.size(), &tr);
    CHECK(status == 0, "two-band at %g: %d", fs, status);
    if (status != 0) return;
    const double lowRate = fs / tr.decimation;
    CHECK(lowRate == 11025.0 || lowRate == 12000.0, "low rate %g at %g", lowRate, fs);
    CHECK(tr.declared_latency_frames == sr.declared_latency_frames, "declared latency %u vs %u", tr.declared_latency_frames, sr.declared_latency_frames);
    CHECK(tr.full_tap_count <= 32768 && tr.low_tap_count <= 32768 && tr.low_tap_count * tr.decimation >= span - 2 * tr.decimation, "tap counts %u %u", tr.full_tap_count, tr.low_tap_count);
    std::vector<double> f;
    for (double x = 20.0; x < 0.4 * fs && x < 20000.0; x *= std::exp2(1.0 / 6.0)) f.push_back(x);
    std::vector<double> m1(f.size()), p1(f.size()), m2(f.size()), p2(f.size());
    CHECK(n60_correct_two_band_response(fs, 1, 0, sr.declared_latency_frames, single.data(), span, nullptr, 0, f.data(), f.size(), m1.data(), p1.data()) == 0, "single response");
    CHECK(n60_correct_two_band_response(fs, tr.decimation, tr.extra_delay_frames, tr.declared_latency_frames, fullTaps.data(), tr.full_tap_count,
                                        lowTaps.data(), tr.low_tap_count, f.data(), f.size(), m2.data(), p2.data()) == 0, "two-band response");
    double worstMag = 0.0, worstPhase = 0.0;
    for (size_t i = 0; i < f.size(); ++i) {
        worstMag = std::max(worstMag, std::fabs(m1[i] - m2[i]));
        double dp = std::fabs(p1[i] - p2[i]);
        dp = std::min(dp, 2.0 * kPi - dp);
        worstPhase = std::max(worstPhase, dp);
    }
    if (verbose) std::printf("  %g: D=%u E=%u N=%u M=%u mag %.4f dB phase %.4f rad\n", fs, tr.decimation, tr.extra_delay_frames, tr.full_tap_count, tr.low_tap_count, worstMag, worstPhase);
    CHECK(worstMag < 0.1, "two-band magnitude within 0.1 dB of single-band at %g: %g", fs, worstMag);
    CHECK(worstPhase < 0.1, "two-band phase within 0.1 rad at %g: %g", fs, worstPhase);
}

}  // namespace

// E38 S1 (Q2 hybrid, correct ABI v9): measured_db_override. NULL, or a struct_size that stops before the field, is
// bit-identical to the seats' design; set, the measured magnitude is the override (exactly, with no smoothing) while
// the excess-phase correction and the coherence are still the seats'.
static bool sameArrays(const GridBuffers &a, const GridBuffers &b, bool magnitude) {
    const size_t bytes = N60_CORRECT_GRID_POINTS * sizeof(double);
    bool same = std::memcmp(a.phase.data(), b.phase.data(), bytes) == 0 && std::memcmp(a.coherence.data(), b.coherence.data(), bytes) == 0 &&
                std::memcmp(a.spread.data(), b.spread.data(), bytes) == 0;
    if (magnitude)
        same = same && std::memcmp(a.db.data(), b.db.data(), bytes) == 0 && std::memcmp(a.measured.data(), b.measured.data(), bytes) == 0 &&
               std::memcmp(a.boost.data(), b.boost.data(), bytes) == 0;
    return same;
}

static void testMeasuredOverride(double fs) {
    Room room;
    buildRoom(room, fs, 3);
    for (uint32_t mode : {N60_CORRECT_MODE_MIXED_PHASE, N60_CORRECT_MODE_MIN_PHASE}) {
        n60_correct_design_params dp{};
        n60_correct_design_defaults(mode, &dp);
        CHECK(dp.measured_db_override == nullptr, "defaults leave the override NULL");
        GridBuffers base, again, old;
        CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &base.grid) == 0, "base design %g", fs);
        CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &again.grid) == 0 && sameArrays(base, again, true),
              "NULL override is bit-identical at %g", fs);
        // A caller built against ABI 8: struct_size ends before the field, whatever the memory holds.
        std::vector<double> junk(N60_CORRECT_GRID_POINTS, 40.0);
        n60_correct_design_params v8 = dp;
        v8.struct_size = uint32_t(offsetof(n60_correct_design_params, measured_db_override));
        v8.measured_db_override = junk.data();
        CHECK(n60_correct_design_channel(&room.problem, 0, &v8, &old.grid) == 0 && sameArrays(base, old, true),
              "ABI 8 struct ignores the field at %g", fs);

        // With no smoothing the measured magnitude is the override exactly; the phase side is unchanged.
        n60_correct_design_params raw = dp;
        raw.smoothing_octaves = 0.0;
        GridBuffers seats, hybrid;
        CHECK(n60_correct_design_channel(&room.problem, 0, &raw, &seats.grid) == 0, "unsmoothed design %g", fs);
        const std::vector<double> f = gridFrequencies();
        std::vector<double> outside(N60_CORRECT_GRID_POINTS);
        for (size_t i = 0; i < outside.size(); ++i) outside[i] = seats.measured[i] + 3.0 * std::sin(std::log2(f[i] / 20.0));
        raw.measured_db_override = outside.data();
        CHECK(n60_correct_design_channel(&room.problem, 0, &raw, &hybrid.grid) == 0, "override design %g", fs);
        double worst = 0, moved = 0;
        for (size_t i = 0; i < outside.size(); ++i) {
            worst = std::max(worst, std::fabs(hybrid.measured[i] - outside[i]));
            moved = std::max(moved, std::fabs(hybrid.db[i] - seats.db[i]));
        }
        CHECK(worst < 1e-9, "measured follows the override at %g (%g dB)", fs, worst);
        CHECK(moved > 1.0, "the correction follows the override at %g (%g dB)", fs, moved);
        CHECK(sameArrays(seats, hybrid, false), "phase, coherence and spread still come from the seats at %g", fs);
        outside[100] = NAN;
        CHECK(n60_correct_design_channel(&room.problem, 0, &raw, &hybrid.grid) == N60_CORRECT_ERR_ARGUMENT, "non-finite override");
    }
}

// ---- E38 S4 (I2, correct ABI v10): timing-only correction, N60_CORRECT_MODE_EXCESS_PHASE_ONLY ----

// Direct-sum magnitude (dB) of single-band taps with a fresh cos and sin per tap: an implementation independent of the
// core's rotating-phasor check.
static double directDb(const std::vector<float> &taps, size_t count, double hz, double fs) {
    double re = 0, im = 0;
    const double w = 2.0 * kPi * hz / fs;
    for (size_t n = 0; n < count; ++n) {
        re += taps[n] * std::cos(w * static_cast<double>(n));
        im -= taps[n] * std::sin(w * static_cast<double>(n));
    }
    return 20.0 * std::log10(std::max(1e-12, std::hypot(re, im)));
}

static std::vector<double> allpassCheckPoints(double low, double high) {
    std::vector<double> p;
    for (uint32_t i = 0;; ++i) {
        const double f = low * std::exp2(i / 48.0);
        if (!(f < high)) break;
        p.push_back(f);
    }
    p.push_back(high);
    return p;
}

// Grid phase at hz, linear in log frequency between grid points.
static double interpolatePhase(const GridBuffers &g, double hz) {
    static const std::vector<double> f = gridFrequencies();
    const auto it = std::lower_bound(f.begin(), f.end(), hz);
    if (it == f.begin()) return g.phase.front();
    if (it == f.end()) return g.phase.back();
    const size_t i = static_cast<size_t>(it - f.begin());
    const double t = std::log(hz / f[i - 1]) / std::log(f[i] / f[i - 1]);
    return g.phase[i - 1] + t * (g.phase[i] - g.phase[i - 1]);
}

// Three RBJ peaking sections (+6 dB at 70 Hz, -6 dB at 220 Hz, +6 dB at 1.2 kHz): a minimum-phase user EQ.
static void applyPeq(std::vector<float> &ir, double fs) {
    const double sections[3][3] = {{70.0, 6.0, 1.0}, {220.0, -6.0, 1.4}, {1200.0, 6.0, 1.0}};
    for (const auto &s : sections) {
        const double a = std::pow(10.0, s[1] / 40.0), w0 = 2 * kPi * s[0] / fs, alpha = std::sin(w0) / (2 * s[2]), c = std::cos(w0);
        const double a0 = 1 + alpha / a;
        const double b0 = (1 + alpha * a) / a0, b1 = -2 * c / a0, b2 = (1 - alpha * a) / a0, a1 = -2 * c / a0, a2 = (1 - alpha / a) / a0;
        double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
        for (float &v : ir) {
            const double x = v, y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
            x2 = x1; x1 = x; y2 = y1; y1 = y;
            v = static_cast<float>(y);
        }
    }
}

// Design: mode 2 writes exactly 0 dB, and its phase, coherence, measured magnitude and spread are bit-identical to mode 1.
// measured_db_override changes measured_db only. Reruns are bit-identical.
static void testTimingOnlyDesign(double fs, uint32_t seats) {
    Room room;
    buildRoom(room, fs, seats);
    if (seats >= 4) divergeSeats(room);
    n60_correct_design_params mixed{}, timing{};
    n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &mixed);
    n60_correct_design_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, &timing);
    CHECK(timing.mode == N60_CORRECT_MODE_EXCESS_PHASE_ONLY, "defaults keep mode 2");
    GridBuffers gm, gt, again;
    CHECK(n60_correct_design_channel(&room.problem, 0, &mixed, &gm.grid) == 0, "mixed design %g/%u", fs, seats);
    CHECK(n60_correct_design_channel(&room.problem, 0, &timing, &gt.grid) == 0, "timing-only design %g/%u", fs, seats);
    bool zeroDb = true;
    for (double v : gt.db) zeroDb = zeroDb && v == 0.0;
    CHECK(zeroDb, "timing-only correction is exactly 0 dB at %g/%u", fs, seats);
    const size_t bytes = N60_CORRECT_GRID_POINTS * sizeof(double);
    CHECK(sameArrays(gm, gt, false), "phase, coherence and spread bit-identical to mixed at %g/%u", fs, seats);
    CHECK(std::memcmp(gm.measured.data(), gt.measured.data(), bytes) == 0, "measured bit-identical to mixed at %g/%u", fs, seats);
    bool anyPhase = false;
    for (double v : gt.phase) anyPhase = anyPhase || v != 0.0;
    CHECK(anyPhase, "timing-only design corrects phase at %g/%u", fs, seats);
    CHECK(n60_correct_design_channel(&room.problem, 0, &timing, &again.grid) == 0 && sameArrays(gt, again, true),
          "timing-only design reruns bit-identical at %g/%u", fs, seats);

    // An outside magnitude moves measured_db only; the correction stays at 0 dB and the phase is unchanged.
    std::vector<double> outside(N60_CORRECT_GRID_POINTS);
    for (size_t i = 0; i < outside.size(); ++i) outside[i] = gt.measured[i] + 4.0 * std::sin(0.05 * static_cast<double>(i));
    n60_correct_design_params withOverride = timing;
    withOverride.measured_db_override = outside.data();
    GridBuffers go;
    CHECK(n60_correct_design_channel(&room.problem, 0, &withOverride, &go.grid) == 0, "override design %g", fs);
    bool zero = true;
    for (double v : go.db) zero = zero && v == 0.0;
    CHECK(zero, "measured_db_override leaves the timing-only correction at 0 dB at %g/%u", fs, seats);
    CHECK(sameArrays(gt, go, false), "override leaves the timing-only phase at %g/%u", fs, seats);
    CHECK(std::memcmp(go.measured.data(), gt.measured.data(), bytes) != 0, "override changes measured_db at %g", fs);

    // Excess group delay at the main seat falls by at least 70% between 30 and 300 Hz (as testMixedPhase).
    if (seats <= 3) {
        const std::vector<double> f = gridFrequencies();
        std::vector<double> excess(N60_CORRECT_GRID_POINTS), residual(N60_CORRECT_GRID_POINTS);
        CHECK(n60_correct_seat_excess_phase(&room.problem, 0, 0, &timing, excess.data(), N60_CORRECT_GRID_POINTS) == 0, "excess");
        for (size_t i = 0; i < residual.size(); ++i) residual[i] = excess[i] + gt.phase[i];
        const double before = rmsGroupDelay(f, excess, nullptr, 30.0, 300.0), after = rmsGroupDelay(f, residual, nullptr, 30.0, 300.0);
        if (verbose) std::printf("  %g/%u: timing-only excess gd %.3f -> %.3f ms\n", fs, seats, before * 1e3, after * 1e3);
        CHECK(before > 0.004 && after < 0.30 * before, "timing-only excess group delay falls >= 70%% at %g/%u: %g -> %g ms", fs, seats,
              before * 1e3, after * 1e3);
    }
}

// Synthesis at the Music 50 ms budget, single band and two-band: all-pass within 0.25 dB, the reported deviation agrees
// with an independent direct DFT within 0.01 dB, peak gain at most 0.3 dB, and the pre-ringing audit runs.
static void testTimingOnlySynthesis(double fs, uint32_t seats) {
    Room room;
    buildRoom(room, fs, seats);
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, &dp);
    const uint32_t tapCount = n60_correct_latency_mode_tap_count(N60_CORRECT_LATENCY_MUSIC_50MS, fs);
    n60_correct_synth_params sp{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, fs, tapCount, 0.05, &sp);
    CHECK(sp.correction_low_hz == 20.0 && sp.correction_high_hz == 20000.0, "synth defaults hold the 20 Hz .. 20 kHz band");
    std::vector<float> taps(tapCount);
    n60_correct_channel_report report{};
    const int32_t status = n60_correct_design_channel_taps(&room.problem, 0, &dp, &sp, taps.data(), taps.size(), &report);
    CHECK(status == 0, "timing-only taps at %g/%u: %d (deviation %g dB, failed bands %u)", fs, seats, status,
          report.synth.allpass_deviation_db, report.prering.failed_count);
    CHECK(report.prering.band_count > 15, "pre-ringing audit runs on mode 2 at %g: %u bands", fs, report.prering.band_count);
    CHECK(report.synth.declared_latency_frames == static_cast<uint32_t>(std::llround(0.05 * fs)), "declared latency at %g", fs);
    CHECK(report.synth.allpass_deviation_db <= N60_CORRECT_ALLPASS_LIMIT_DB, "all-pass within 0.25 dB at %g/%u: %g", fs, seats,
          report.synth.allpass_deviation_db);
    CHECK(report.synth.peak_gain_db <= 0.3, "peak gain at most 0.3 dB at %g/%u: %g", fs, seats, report.synth.peak_gain_db);
    if (verbose) std::printf("  %g/%u: timing-only deviation %.4f dB peak %.4f dB\n", fs, seats, report.synth.allpass_deviation_db,
                             report.synth.peak_gain_db);
    if (seats == 3) {
        double worst = 0;
        for (double f : allpassCheckPoints(20.0, std::min(20000.0, 0.45 * fs))) worst = std::max(worst, std::fabs(directDb(taps, tapCount, f, fs)));
        CHECK(std::fabs(worst - report.synth.allpass_deviation_db) < 0.01, "deviation %g agrees with a direct DFT %g at %g",
              report.synth.allpass_deviation_db, worst, fs);
        // Reruns are bit-identical.
        std::vector<float> rerun(tapCount);
        n60_correct_channel_report r2{};
        CHECK(n60_correct_design_channel_taps(&room.problem, 0, &dp, &sp, rerun.data(), rerun.size(), &r2) == 0 &&
                  std::memcmp(rerun.data(), taps.data(), taps.size() * sizeof(float)) == 0,
              "timing-only taps bit-identical on rerun at %g", fs);

        // Two-band: the same design through the two-band stage is all-pass too.
        GridBuffers g;
        CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &g.grid) == 0, "grid");
        std::vector<float> full(32768), low(32768);
        n60_correct_two_band_report tr{};
        const int32_t two = n60_correct_synthesize_two_band(&sp, &g.grid, full.data(), full.size(), low.data(), low.size(), &tr);
        CHECK(two == 0, "two-band timing-only at %g: %d (%g dB)", fs, two, tr.allpass_deviation_db);
        CHECK(tr.allpass_deviation_db <= N60_CORRECT_ALLPASS_LIMIT_DB && tr.peak_gain_db <= 0.3, "two-band all-pass at %g: %g dB, peak %g",
              fs, tr.allpass_deviation_db, tr.peak_gain_db);
        // Mixed synthesis of the same zero-dB grid keeps its half-Hann pre-window and is not checked (mode 1 unchanged):
        // it reports no deviation, and its level does move, which is why mode 2 projects onto an all-pass.
        n60_correct_synth_params mixed = sp;
        mixed.mode = N60_CORRECT_MODE_MIXED_PHASE;
        std::vector<float> mixedTaps(tapCount);
        n60_correct_synth_report mr{};
        CHECK(n60_correct_synthesize(&mixed, &g.grid, mixedTaps.data(), mixedTaps.size(), &mr) == 0 && mr.allpass_deviation_db == 0.0,
              "mode 1 reports no deviation at %g", fs);
        double mixedWorst = 0;
        for (double f : allpassCheckPoints(20.0, std::min(20000.0, 0.45 * fs)))
            mixedWorst = std::max(mixedWorst, std::fabs(directDb(mixedTaps, tapCount, f, fs)));
        CHECK(mixedWorst > N60_CORRECT_ALLPASS_LIMIT_DB, "mixed taps of a zero-dB grid are not all-pass at %g: %g dB", fs, mixedWorst);
        // Mode 2 keeps the target phase: the response with the declared delay removed is within 0.1 rad RMS of the grid
        // phase from 30 Hz to the phase limit.
        const double latency = std::llround(0.05 * fs);
        double sum = 0;
        size_t count = 0;
        for (double f : allpassCheckPoints(30.0, dp.phase_limit_hz)) {
            double re = 0, im = 0;
            const double w = 2.0 * kPi * f / fs;
            for (size_t n = 0; n < tapCount; ++n) {
                re += taps[n] * std::cos(w * (static_cast<double>(n) - latency));
                im -= taps[n] * std::sin(w * (static_cast<double>(n) - latency));
            }
            const double target = interpolatePhase(g, f);
            const double d = std::remainder(std::atan2(im, re) - target, 2.0 * kPi);
            sum += d * d;
            ++count;
        }
        const double rms = std::sqrt(sum / static_cast<double>(count));
        if (verbose) std::printf("  %g: timing-only phase error %.4f rad RMS, mixed level %.3f dB\n", fs, rms, mixedWorst);
        CHECK(rms < 0.1, "timing-only taps follow the target phase at %g: %g rad RMS", fs, rms);
    }
}

// Note 2: a minimum-phase user EQ in front of the room does not change the timing-only correction below the phase limit.
static void testTimingOnlyIgnoresPeq(double fs) {
    Room room, eq;
    buildRoom(room, fs, 3);
    buildRoom(eq, fs, 3);
    for (std::vector<float> &ir : eq.irs) applyPeq(ir, fs);
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, &dp);
    GridBuffers plain, filtered;
    CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &plain.grid) == 0, "plain");
    CHECK(n60_correct_design_channel(&eq.problem, 0, &dp, &filtered.grid) == 0, "with PEQ");
    const std::vector<double> f = gridFrequencies();
    double worst = 0, worstHz = 0;
    bool zero = true;
    for (size_t i = 0; i < f.size(); ++i) {
        zero = zero && filtered.db[i] == 0.0;
        if (f[i] >= dp.phase_limit_hz) continue;
        const double d = std::fabs(plain.phase[i] - filtered.phase[i]);
        if (d > worst) { worst = d; worstHz = f[i]; }
    }
    CHECK(zero, "PEQ seats still give 0 dB at %g", fs);
    if (verbose) std::printf("  %g: PEQ phase difference %.4f rad at %g Hz\n", fs, worst, worstHz);
    CHECK(worst < 0.05, "minimum-phase PEQ leaves the timing-only phase within 0.05 rad at %g: %g at %g Hz", fs, worst, worstHz);
}

// Refusals, bands, status names and the ABI 9 struct.
static void testTimingOnlyRefusals(double fs) {
    Room room;
    buildRoom(room, fs, 3);
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, &dp);
    GridBuffers g;
    CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &g.grid) == 0, "design");

    // An over-short tap count truncates the all-pass response: refused by name, with the deviation reported.
    const uint32_t latency = static_cast<uint32_t>(std::llround(0.05 * fs));
    const uint32_t shortCount = latency + std::max<uint32_t>(65, static_cast<uint32_t>(0.002 * fs));
    n60_correct_synth_params sp{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, fs, shortCount, 0.05, &sp);
    std::vector<float> taps(shortCount);
    n60_correct_synth_report sr{};
    const int32_t refused = n60_correct_synthesize(&sp, &g.grid, taps.data(), taps.size(), &sr);
    CHECK(refused == N60_CORRECT_ERR_NOT_ALLPASS, "over-short timing-only filter refused at %g: %d (%g dB)", fs, refused, sr.allpass_deviation_db);
    CHECK(sr.allpass_deviation_db > N60_CORRECT_ALLPASS_LIMIT_DB, "refusal reports the deviation at %g: %g", fs, sr.allpass_deviation_db);
    CHECK(n60_correct_synthesize(&sp, &g.grid, taps.data(), taps.size(), nullptr) == N60_CORRECT_ERR_NOT_ALLPASS, "refused without a report");
    n60_correct_channel_report cr{};
    CHECK(n60_correct_design_channel_taps(&room.problem, 0, &dp, &sp, taps.data(), taps.size(), &cr) == N60_CORRECT_ERR_NOT_ALLPASS,
          "one-call design refuses too at %g", fs);
    // The same short filter in mixed mode is not checked (modes 0 and 1 are unchanged).
    n60_correct_synth_params mixed = sp;
    mixed.mode = N60_CORRECT_MODE_MIXED_PHASE;
    n60_correct_synth_report mr{};
    CHECK(n60_correct_synthesize(&mixed, &g.grid, taps.data(), taps.size(), &mr) == 0 && mr.allpass_deviation_db == 0.0, "mixed unchecked");

    // A caller built against ABI 9: struct_size ends before the band, whatever the memory holds; the defaults apply.
    const uint32_t tapCount = n60_correct_latency_mode_tap_count(N60_CORRECT_LATENCY_MUSIC_50MS, fs);
    n60_correct_synth_params full{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, fs, tapCount, 0.05, &full);
    n60_correct_synth_params v9 = full;
    v9.struct_size = uint32_t(offsetof(n60_correct_synth_params, correction_low_hz));
    v9.correction_low_hz = -5.0;
    v9.correction_high_hz = NAN;
    std::vector<float> a(tapCount), b(tapCount);
    n60_correct_synth_report ra{}, rb{};
    CHECK(n60_correct_synthesize(&full, &g.grid, a.data(), a.size(), &ra) == 0, "full struct");
    CHECK(n60_correct_synthesize(&v9, &g.grid, b.data(), b.size(), &rb) == 0, "ABI 9 struct uses the default band");
    CHECK(std::memcmp(a.data(), b.data(), a.size() * sizeof(float)) == 0 && ra.allpass_deviation_db == rb.allpass_deviation_db, "same result");
    // Modes 0 and 1 ignore the band fields entirely.
    for (uint32_t mode : {N60_CORRECT_MODE_MIN_PHASE, N60_CORRECT_MODE_MIXED_PHASE}) {
        n60_correct_synth_params m{}, junk{};
        n60_correct_synth_defaults(mode, fs, tapCount, mode == N60_CORRECT_MODE_MIN_PHASE ? 0.0 : 0.05, &m);
        junk = m;
        junk.correction_low_hz = NAN;
        junk.struct_size = uint32_t(offsetof(n60_correct_synth_params, correction_low_hz));
        CHECK(n60_correct_synthesize(&m, &g.grid, a.data(), a.size(), nullptr) == 0 &&
                  n60_correct_synthesize(&junk, &g.grid, b.data(), b.size(), nullptr) == 0 &&
                  std::memcmp(a.data(), b.data(), a.size() * sizeof(float)) == 0,
              "mode %u is unaffected by the band fields at %g", mode, fs);
    }
    // A band that is not a band is refused.
    n60_correct_synth_params bad = full;
    bad.correction_low_hz = 30000.0;
    CHECK(n60_correct_synthesize(&bad, &g.grid, a.data(), a.size(), nullptr) == N60_CORRECT_ERR_ARGUMENT, "empty band refused");
    bad = full;
    bad.correction_high_hz = NAN;
    CHECK(n60_correct_synthesize(&bad, &g.grid, a.data(), a.size(), nullptr) == N60_CORRECT_ERR_ARGUMENT, "non-finite band refused");
    // Unknown modes stay refused.
    n60_correct_design_params unknown = dp;
    unknown.mode = 3;
    CHECK(n60_correct_design_channel(&room.problem, 0, &unknown, &g.grid) == N60_CORRECT_ERR_ARGUMENT, "mode 3 refused");
    const std::string name = n60_correct_status_name(N60_CORRECT_ERR_NOT_ALLPASS);
    CHECK(name.find("0.25 dB") != std::string::npos, "status name: %s", name.c_str());
}

// E30 S2: strength scales the magnitude correction in dB and the excess phase; 1 is the v11 design bit for bit (also when
// the struct ends before the field), 0 is exactly 0 dB and 0 rad, 0.5 is half the dB on the grid; the seat spread,
// coherence, measured magnitude and boost limit do not move; timing only ignores it; out of range is refused.
static void testStrength(double fs, uint32_t seats) {
    Room room;
    buildRoom(room, fs, seats);
    n60_correct_design_params dp{};
    n60_correct_design_defaults(N60_CORRECT_MODE_MIXED_PHASE, &dp);
    CHECK(dp.strength == 1.0, "defaults strength 1");
    GridBuffers full, v11, half, zero, again;
    CHECK(n60_correct_design_channel(&room.problem, 0, &dp, &full.grid) == 0, "full %g/%u", fs, seats);
    n60_correct_design_params old = dp;
    old.strength = 0.3;  // ignored: the struct ends before the field
    old.struct_size = static_cast<uint32_t>(offsetof(n60_correct_design_params, strength));
    CHECK(n60_correct_design_channel(&room.problem, 0, &old, &v11.grid) == 0 && sameArrays(full, v11, true),
          "a v11 struct designs bit-identically at %g/%u", fs, seats);
    n60_correct_design_params h = dp;
    h.strength = 0.5;
    CHECK(n60_correct_design_channel(&room.problem, 0, &h, &half.grid) == 0, "half %g/%u", fs, seats);
    double worst = 0.0, worstPhase = 0.0, peak = 0.0;
    for (size_t i = 0; i < full.db.size(); ++i) {
        worst = std::max(worst, std::fabs(half.db[i] - 0.5 * full.db[i]));
        worstPhase = std::max(worstPhase, std::fabs(half.phase[i] - 0.5 * full.phase[i]));
        peak = std::max(peak, std::fabs(full.db[i]));
    }
    CHECK(peak > 1.0, "the full design corrects at %g/%u", fs, seats);
    CHECK(worst < 1e-12 && worstPhase < 1e-12, "half strength is half the dB (%g) and half the phase (%g) at %g/%u", worst, worstPhase, fs, seats);
    const size_t bytes = N60_CORRECT_GRID_POINTS * sizeof(double);
    CHECK(std::memcmp(half.coherence.data(), full.coherence.data(), bytes) == 0 && std::memcmp(half.measured.data(), full.measured.data(), bytes) == 0 &&
              std::memcmp(half.spread.data(), full.spread.data(), bytes) == 0 && std::memcmp(half.boost.data(), full.boost.data(), bytes) == 0,
          "coherence, measured, spread and boost limit unchanged at %g/%u", fs, seats);
    n60_correct_design_params z = dp;
    z.strength = 0.0;
    CHECK(n60_correct_design_channel(&room.problem, 0, &z, &zero.grid) == 0, "zero %g/%u", fs, seats);
    bool exact = true;
    for (size_t i = 0; i < zero.db.size(); ++i) exact = exact && zero.db[i] == 0.0 && zero.phase[i] == 0.0 && !std::signbit(zero.db[i]);
    CHECK(exact, "strength 0 is exactly 0 dB and 0 rad at %g/%u", fs, seats);
    CHECK(n60_correct_design_channel(&room.problem, 0, &z, &again.grid) == 0 && sameArrays(zero, again, true), "zero reruns bit-identical");

    // Strength 0 synthesises a bit-exact pass: the unit impulse (minimum phase and the mixed-phase room FIR).
    n60_correct_synth_params sp{};
    n60_correct_synth_defaults(N60_CORRECT_MODE_MIN_PHASE, fs, 2048, 0.0, &sp);
    std::vector<float> taps(2048, -1.0f);
    CHECK(n60_correct_synthesize(&sp, &zero.grid, taps.data(), taps.size(), nullptr) == 0, "synth zero %g", fs);
    bool delta = taps[0] == 1.0f;
    for (size_t i = 1; i < taps.size(); ++i) delta = delta && taps[i] == 0.0f;
    CHECK(delta, "strength 0 synthesises the unit impulse at %g/%u", fs, seats);

    // Timing only ignores strength; out of range and non-finite are refused.
    n60_correct_design_params t = dp, ts = dp;
    n60_correct_design_defaults(N60_CORRECT_MODE_EXCESS_PHASE_ONLY, &t);
    ts = t;
    ts.strength = 0.0;
    GridBuffers gt, gts;
    CHECK(n60_correct_design_channel(&room.problem, 0, &t, &gt.grid) == 0 && n60_correct_design_channel(&room.problem, 0, &ts, &gts.grid) == 0 &&
              sameArrays(gt, gts, true), "timing only is unchanged by strength at %g/%u", fs, seats);
    n60_correct_design_params bad = dp;
    bad.strength = 1.01;
    CHECK(n60_correct_design_channel(&room.problem, 0, &bad, &zero.grid) == N60_CORRECT_ERR_ARGUMENT, "strength above 1");
    bad.strength = -0.1;
    CHECK(n60_correct_design_channel(&room.problem, 0, &bad, &zero.grid) == N60_CORRECT_ERR_ARGUMENT, "strength below 0");
    bad.strength = std::nan("");
    CHECK(n60_correct_design_channel(&room.problem, 0, &bad, &zero.grid) == N60_CORRECT_ERR_ARGUMENT, "strength NaN");
}

int main(int argc, char **argv) {
    verbose = argc > 1 && std::strcmp(argv[1], "-v") == 0;
    testBasics();
    for (double fs : kRates) {
        const auto t0 = std::chrono::steady_clock::now();
        testMinimumPhase(fs);
        testMinimumPhaseMode(fs);
        testMixedPhase(fs, 1);
        testMixedPhase(fs, 3);
        testReferenceRoom(fs);
        testSynthesisAndAudit(fs);
        testSixSeats(fs);
        testWeightMovesTowardSeat(fs);
        testLatencyModes(fs);
        testTwoBand(fs);
        testMeasuredOverride(fs);
        for (uint32_t seats : {1u, 3u, 4u, 5u, 6u}) testTimingOnlyDesign(fs, seats);
        for (uint32_t seats : {1u, 3u, 6u}) testTimingOnlySynthesis(fs, seats);
        for (uint32_t seats : {1u, 3u, 5u}) testStrength(fs, seats);
        testTimingOnlyIgnoresPeq(fs);
        testTimingOnlyRefusals(fs);
        const double s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        if (verbose) std::printf("rate %g done in %.2f s\n", fs, s);
    }
    if (failures == 0) std::printf("test_correct: OK\n");
    return failures == 0 ? 0 : 1;
}
