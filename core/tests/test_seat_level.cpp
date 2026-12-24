// E30 S4: the seat level maths at the eight standard rates. The closed-form loudness of the Setup noise equals what the
// loudness meter reads from the generator stage; the calibration offset and the estimate are exact inverses; inputs outside
// their ranges are refused.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "n60/measure.h"

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate = 0) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f\n", what, rate); ++failures; }
}

// Short-term LUFS of the generator's band-limited pink on `lanes` lanes, unit weights.
double renderedLufs(double rate, float low, float high, float levelDb, uint32_t lanes) {
    float p[11] = {(float)N60_GENERATOR_BAND_PINK, levelDb, -6, 1000, low, high, 16384, 7, 1, 1, 60};
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_GENERATOR;
    s.stageId = 5;
    s.laneA = N60_LANE_ALL;
    s.params = p;
    s.paramCount = 11;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 4096;
    d.inputChannels = d.outputChannels = lanes;
    d.stages = &s;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    const n60_status st = n60_graph_build(&d, &g);
    if (st != N60_STATUS_OK) { std::fprintf(stderr, "generator build %d\n", (int)st); return NAN; }
    n60_measure_loudness_meter *meter = nullptr;
    const std::vector<double> weights(lanes, 1.0);
    if (n60_measure_loudness_create(rate, weights.data(), lanes, &meter) != N60_MEASURE_OK) return NAN;
    std::vector<std::vector<float>> in(lanes, std::vector<float>(4096)), out = in;
    std::vector<const float *> ip;
    std::vector<float *> op;
    for (uint32_t c = 0; c < lanes; ++c) { ip.push_back(in[c].data()); op.push_back(out[c].data()); }
    // The table repeats after 2 s or more; read the integrated value over a long run so it covers whole periods closely.
    const size_t total = (size_t)(24 * rate);
    for (size_t done = 0; done < total; done += 4096) {
        n60_graph_process(g, ip.data(), op.data(), 4096);
        if (done > (size_t)rate) n60_measure_loudness_process_planar(meter, op.data(), lanes, 4096);
    }
    n60_measure_loudness_readout r;
    std::memset(&r, 0, sizeof r);
    r.structSize = sizeof r;
    n60_measure_loudness_read(meter, 1, &r);
    n60_measure_loudness_destroy(meter);
    n60_graph_retire(g);
    return r.integrated;
}
}  // namespace

// Channels of weight 1 each.
static double pinkLufs(double rate, double low, double high, double level, uint32_t channels) {
    const double ones[2] = {1, 1};
    return n60_measure_band_pink_lufs(rate, low, high, level, ones, channels);
}

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        const struct { float low, high; } bands[] = {{500, 2000}, {20, 19000}, {40, 120}};
        for (const auto &b : bands) {
            const double want = pinkLufs(rate, b.low, b.high, -30, 2);
            const double got = renderedLufs(rate, b.low, b.high, -30, 2);
            if (std::fabs(want - got) >= 0.1) std::fprintf(stderr, "band %.0f-%.0f: %.3f, meter %.3f\n", b.low, b.high, want, got);
            check(std::fabs(want - got) < 0.1, "closed-form noise loudness against the meter", rate);
        }
        const double one = pinkLufs(rate, 500, 2000, -30, 1), quiet = pinkLufs(rate, 500, 2000, -50, 1);
        check(std::fabs(one - quiet - 20) < 1e-9, "20 dB of level is 20 LU", rate);
        check(std::fabs(pinkLufs(rate, 500, 2000, -30, 2) - one - 3.0103) < 1e-4, "two channels add 3 dB", rate);
        // The whole chain: calibrate at one volume, then the estimate at others is SPL truth for the same gain change.
        const double lufs = pinkLufs(rate, 500, 2000, -30, 2);
        double k = 0;
        check(n60_measure_seat_calibration_offset(75, lufs, -12, &k) == N60_MEASURE_OK, "calibrate", rate);
        for (double volume : {-40.0, -12.0, 0.0}) {
            for (double programme : {-35.0, -20.0, -10.0}) {
                const double truth = 75 + (programme - lufs) + (volume + 12);
                check(std::fabs(n60_measure_seat_level_db(k, programme, volume) - truth) < 0.1, "estimate equals K + LUFS + volume", rate);
            }
        }
        check(std::isnan(pinkLufs(rate, 500, 0.46 * rate, -30, 1)), "band above 0.45 fs refused", rate);
    }
    // A sine at the file's sensitivity reads 94 dB SPL on the meter (which reads a full-scale sine as -3.01 dB).
    check(std::fabs(n60_measure_seat_sensitivity_offset_db(-26) + (-26 - 3.010299956639812) - 94) < 1e-9, "sensitivity");
    check(std::isnan(n60_measure_seat_sensitivity_offset_db(1)) && std::isnan(n60_measure_seat_sensitivity_offset_db(NAN))
          && std::isnan(n60_measure_seat_sensitivity_offset_db(-121)), "sensitivity range");
    double k = 7;
    for (double spl : {44.9, 120.1, (double)NAN, (double)INFINITY}) check(n60_measure_seat_calibration_offset(spl, -30, 0, &k) != 0, "SPL range");
    for (double l : {-70.1, 0.1, (double)NAN}) check(n60_measure_seat_calibration_offset(75, l, 0, &k) != 0, "LUFS range");
    for (double v : {-121.0, 25.0, (double)NAN, (double)-INFINITY}) check(n60_measure_seat_calibration_offset(75, -30, v, &k) != 0, "volume range");
    check(k == 7 && n60_measure_seat_calibration_offset(75, -30, 0, nullptr) != 0, "a refusal writes nothing");
    check(std::isnan(n60_measure_seat_level_db(100, NAN, 0)) && std::isnan(n60_measure_seat_level_db(100, -20, NAN))
          && std::isnan(n60_measure_seat_level_db(NAN, -20, 0)), "no reading without every input");
    check(n60_measure_seat_programme_level_db(105, -5) == 80 && n60_measure_seat_programme_level_db(105, -INFINITY) == 0
          && n60_measure_seat_programme_level_db(200, 0) == 140 && std::isnan(n60_measure_seat_programme_level_db(105, NAN))
          && std::isnan(n60_measure_seat_programme_level_db(NAN, 0)), "programme level and its clamp");
    for (double r : {7999.0, 768001.0, (double)NAN}) check(std::isnan(pinkLufs(r, 500, 2000, -30, 1)), "rate range");
    check(std::isnan(pinkLufs(48000, 2000, 500, -30, 1)) && std::isnan(pinkLufs(48000, 5, 500, -30, 1))
          && std::isnan(pinkLufs(48000, 500, 2000, 1, 1)) && std::isnan(pinkLufs(48000, 500, 2000, -30, 0)), "band, level and weight ranges");
    const double bad[2] = {1, -1};
    check(std::isnan(n60_measure_band_pink_lufs(48000, 500, 2000, -30, bad, 2)) && std::isnan(n60_measure_band_pink_lufs(48000, 500, 2000, -30, nullptr, 1)), "bad weights");
    // Headroom of the contour boost: reference 80, 30 dB under: 7.5 dB, scaled by strength, capped, less the master gain.
    auto near = [](double a, double b) { return std::fabs(a - b) < 1e-6; };
    check(near(n60_measure_seat_contour_headroom_db(50, 1, 80, 1, 12), 7.5) && near(n60_measure_seat_contour_headroom_db(50, 1, 80, 0.5, 12), 3.75), "contour headroom");
    check(near(n60_measure_seat_contour_headroom_db(0, 1, 80, 1, 12), 12) && n60_measure_seat_contour_headroom_db(90, 1, 80, 1, 12) == 0, "contour headroom cap and cut");
    check(near(n60_measure_seat_contour_headroom_db(50, std::pow(10, -4 / 20.0), 80, 1, 12), 4.5), "master gain after the stage counts");
    check(n60_measure_seat_contour_headroom_db(50, 0, 80, 1, 12) == 0 && std::isnan(n60_measure_seat_contour_headroom_db(NAN, 1, 80, 1, 12))
          && std::isnan(n60_measure_seat_contour_headroom_db(50, 1.1, 80, 1, 12)), "contour headroom ranges");
    // ABI v36: the level under the graph's own gain. Reference 80, strength 1, cap 12.
    auto at = [](double seat, double gain, double other, double most, double master = 1, double boost = 12) {
        return n60_measure_seat_level_at_stage_db(seat, gain, master, 80, 1, boost, other, most);
    };
    check(at(60, 0, 0, 0) == 60 && at(60, -6, 5, 0) == 54 && at(60, 4, 0, 0) == 64, "static gain moves the level, off reserves nothing");
    // 30 dB under without the reserve: L = 50 - (80 - L) / 4, so L = 40 and the reserve is 10 dB, not 7.5.
    check(near(at(50, 0, 0, 24), 40) && near(n60_measure_seat_contour_headroom_db(40, 1, 80, 1, 12), 10), "level and reserve agree");
    check(near(at(50, 0, 6, 24), 32) && near(at(50, 0, 0, 6), 44), "the EQ's reserve counts, the limit holds");
    check(near(at(20, 0, 0, 24), 8) && near(at(100, 0, 0, 24), 100), "the boost cap, and none above the reference");
    for (double seat = 0; seat <= 140; seat += 7) for (double gain : {-20.0, 0.0, 9.0}) for (double other : {0.0, 7.5})
        for (double most : {3.0, 12.0, 24.0}) for (double master : {0.05, 0.5, 1.0}) for (double boost : {6.0, 20.0}) {
            const double level = at(seat, gain, other, most, master, boost);
            const double reserve = std::min(most, other + n60_measure_seat_contour_headroom_db(level, master, 80, 1, boost));
            check(near(level, std::clamp(seat + gain - reserve, 0.0, 140.0)), "the reserve computed from the level gives the level");
        }
    check(std::isnan(at(NAN, 0, 0, 24)) && std::isnan(at(50, NAN, 0, 24)) && std::isnan(at(50, 0, -1, 24)) && std::isnan(at(50, 0, 0, -1))
          && std::isnan(at(50, 0, 0, INFINITY)) && std::isnan(at(50, 0, 0, 24, 1.1)), "level at the stage ranges");
    if (failures) return 1;
    std::puts("n60core seat level: ok");
    return 0;
}
