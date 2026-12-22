// E30 S4: seat level, acoustic reference-lab probe (eight standard rates).
//
// A virtual room adds ROOM_DB between the app's output and the seat. The Setup noise (generator, band-limited pink
// 500 Hz to 2 kHz at -30 dBFS on two lanes) is metered for its loudness, the "SPL" reading is that loudness + ROOM_DB +
// the device volume, and the core turns it into the calibration offset. Then a -20 LUFS-class 1 kHz programme plays
// through the LOUDNESS stage (per-band contour, source 2, [33] from the core) at several master gains. Lines:
//   noise <rate> <meter_lufs> <closed_form_lufs>
//   seat  <rate> <master_db> <device_db> <estimated_phons> <low_db> <high_db> <programme_level_db>
//   read  <rate> <master_db> <device_db> <output_lufs> <estimate_db>
// The Python driver holds the independent model and limits.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "n60/measure.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kRoomDb = 101.5;

static n60_graph *build(double rate, uint32_t kind, const float *p, uint32_t count) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = 5;
    s.laneA = kind == N60_STAGE_LOUDNESS ? 0 : N60_LANE_ALL;
    s.laneB = kind == N60_STAGE_LOUDNESS ? 1 : 0;
    s.params = p;
    s.paramCount = count;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = 2;
    d.stages = &s;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    return n60_graph_build(&d, &g) == N60_STATUS_OK ? g : nullptr;
}

// Runs `seconds` of a sine (hz 0: silence, for the generator) and returns the integrated loudness after `skip` seconds.
static double run(n60_graph *g, double rate, double hz, double amp, double gain, double seconds, double skip) {
    n60_measure_loudness_meter *m = nullptr;
    const double w[2] = {1, 1};
    if (n60_measure_loudness_create(rate, w, 2, &m) != N60_MEASURE_OK) return NAN;
    float in[512], l[512], r[512];
    const float *ip[2] = {in, in};
    float *op[2] = {l, r};
    for (size_t done = 0; done < (size_t)(seconds * rate); done += 512) {
        for (size_t i = 0; i < 512; ++i) in[i] = (float)(amp * std::sin(2 * M_PI * hz * (double)(done + i) / rate));
        n60_graph_process(g, ip, op, 512);
        for (int i = 0; i < 512; ++i) { l[i] = (float)(l[i] * gain); r[i] = (float)(r[i] * gain); }
        if ((double)done >= skip * rate) n60_measure_loudness_process_planar(m, op, 2, 512);
    }
    n60_measure_loudness_readout out;
    std::memset(&out, 0, sizeof out);
    out.structSize = sizeof out;
    n60_measure_loudness_read(m, 1, &out);
    n60_measure_loudness_destroy(m);
    return out.integrated;
}

// Channels of weight 1 each.
static double pinkLufs(double rate, double low, double high, double level, uint32_t channels) {
    const double ones[2] = {1, 1};
    return n60_measure_band_pink_lufs(rate, low, high, level, ones, channels);
}

int main() {
    for (double rate : kRates) {
        const float gen[11] = {(float)N60_GENERATOR_BAND_PINK, -30, -6, 1000, 500, 2000, 16384, 7, 1, 1, 60};
        n60_graph *g = build(rate, N60_STAGE_GENERATOR, gen, 11);
        if (!g) return 2;
        const double metered = run(g, rate, 0, 0, 1, 20, 1);
        n60_graph_retire(g);
        const double closed = pinkLufs(rate, 500, 2000, -30, 2);
        std::printf("noise %.0f %.6f %.6f\n", rate, metered, closed);
        for (double deviceDb : {0.0, -14.0}) {
            double k = 0;
            if (n60_measure_seat_calibration_offset(metered + kRoomDb + deviceDb, closed, deviceDb, &k) != N60_MEASURE_OK) return 3;
            const double seat = n60_measure_seat_programme_level_db(k, deviceDb);
            for (double masterDb : {0.0, -10.0, -25.0, -45.0}) {
                const float master = (float)std::pow(10.0, masterDb / 20);
                float p[34] = {0, 0, -20, 10, 0.5f, 2, 1, 1, 1, 2, 80, 12, 3, master, 0, 0, 300, 3500, 6, 3, 9, 200, 80, 600,
                               -60, 3, 7, 12, 800, 0.1f, 0.5f, 0.3f, 0, (float)seat};
                n60_graph *lg = build(rate, N60_STAGE_LOUDNESS, p, 34);
                if (!lg) return 4;
                const double lufs = run(lg, rate, 1000, 0.1, master, 2, 1);
                n60_loudness_readback rb;
                std::memset(&rb, 0, sizeof rb);
                rb.structSize = sizeof rb;
                n60_graph_read_loudness(lg, 5, &rb);
                n60_graph_retire(lg);
                std::printf("seat %.0f %.1f %.1f %.6f %.6f %.6f %.6f\n", rate, masterDb, deviceDb, rb.estimatedPhons,
                            rb.lowCompensationDb, rb.highCompensationDb, seat);
                std::printf("read %.0f %.1f %.1f %.6f %.6f\n", rate, masterDb, deviceDb, lufs, n60_measure_seat_level_db(k, lufs, deviceDb));
            }
        }
    }
    return 0;
}
