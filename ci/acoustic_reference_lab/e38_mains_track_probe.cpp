// E38 S49 (G191): Continuous Tracking of the Mains Notch, acoustic reference-lab probe (eight standard rates, 50 and 60 Hz).
// The narrowest notch the app offers (Q 60), 30 dB deep, where a drift costs most.
//
// The stage, its hum detector and n60_mains_tracker_update run as the app runs them: a reading a second, a retune as one live
// parameter. A quiet hum starts at the mains frequency, drifts up by 0.4 Hz in 20 s and stays; then the hum stops and a loud bass
// line plays around it. Levels are measured on the output, never through a readback:
//   hum <rate> <mains> <second> <hum Hz> <notch Hz> <dB>   output over input in the last half of that second
//   bass <rate> <mains> <note Hz> <notch Hz> <dB>          the same for each held bass note
//   fold <rate> <mains> <tone Hz> <notch Hz> <confidence>  after each held tone that the detector's decimation (rate / D, about
//                                                          1 kHz) folds onto or next to the hum; then the hum comes back (E38 S50, G195)
//   back <rate> <mains> <notch Hz> <dB>                    the hum again after those, 0.1 Hz on
//   step <rate> <mains> <x>                                largest second difference of the output over the largest a tone of the
//                                                          input's level has (a click at a retune shows here)
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const uint32_t kBlock = 480;

struct Player {
    double rate, notch, confidence = 0, phase = 0, curve = 0, before[2] = {0, 0};
    n60_graph *g = nullptr;
    n60_mains_tracker tracker;
    float params[26];

    Player(double r, double mains) : rate(r), notch(mains) {
        std::memset(params, 0, sizeof params);
        params[2] = 20; params[3] = 1; params[4] = 1; params[5] = (float)mains; params[6] = 1; params[7] = 60; params[8] = 1;
        params[9] = (float)mains;
        for (int i = 10; i < 26; ++i) params[i] = -30;
        n60_stage_desc stage;
        std::memset(&stage, 0, sizeof stage);
        stage.structSize = sizeof stage;
        stage.kind = N60_STAGE_CLEANUP;
        stage.stageId = 7;
        stage.laneB = 1;
        stage.params = params;
        stage.paramCount = 26;
        n60_graph_desc desc;
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = kBlock;
        desc.inputChannels = desc.outputChannels = 2;
        desc.stages = &stage;
        desc.stageCount = 1;
        if (n60_graph_build(&desc, &g) != N60_STATUS_OK) g = nullptr;
        std::memset(&tracker, 0, sizeof tracker);
        tracker.structSize = sizeof tracker;
    }
    ~Player() { n60_graph_retire(g); }

    /// One second of a tone, then one tracking step. Returns output over input (dB) of its last half.
    double second(double hz, double amplitude, bool measureCurve) {
        std::vector<float> l(kBlock), r(kBlock);
        const uint64_t frames = (uint64_t)rate;
        double in = 0, out = 0;
        const double w = 2 * M_PI * hz / rate;
        for (uint64_t at = 0; at < frames; at += kBlock) {
            const uint32_t n = (uint32_t)std::fmin((double)kBlock, (double)(frames - at));
            for (uint32_t i = 0; i < n; ++i) {
                phase += w;
                l[i] = r[i] = (float)(amplitude * std::sin(phase));
                if (at + i >= frames / 2) in += (double)l[i] * l[i];
            }
            float *io[2] = {l.data(), r.data()};
            n60_graph_process(g, io, io, n);
            for (uint32_t i = 0; i < n; ++i) {
                if (at + i >= frames / 2) out += (double)l[i] * l[i];
                if (measureCurve) curve = std::fmax(curve, std::fabs(l[i] - 2 * before[0] + before[1]) / (amplitude * w * w));
                before[1] = before[0];
                before[0] = l[i];
            }
        }
        n60_mains_readback reading;
        std::memset(&reading, 0, sizeof reading);
        reading.structSize = sizeof reading;
        double to = 0;
        confidence = NAN;
        if (n60_graph_read_mains(g, 7, &reading) != N60_STATUS_OK ||
            n60_mains_tracker_update(&tracker, &reading, notch, &to) != N60_STATUS_OK) return NAN;
        confidence = reading.confidence;
        if (to > 0) {
            const n60_param_record rec = {7, 5, (float)to, 0};
            if (n60_graph_post_params(g, &rec, 1) != N60_STATUS_OK) return NAN;
            notch = to;
        }
        n60_graph_collect(g);
        return 10 * std::log10(out / in);
    }
};

int main() {
    for (double rate : kRates) {
        for (double mains : {50.0, 60.0}) {
            Player p(rate, mains);
            if (p.g == nullptr) return 2;
            for (int s = 0; s < 30; ++s) {
                const double hz = mains + std::fmin(0.4, 0.02 * s), notch = p.notch;
                const double db = p.second(hz, 0.02, s > 1);
                if (std::isnan(db)) return 3;
                std::printf("hum %.0f %.0f %d %.4f %.6f %.6f\n", rate, mains, s, hz, notch, db);
            }
            std::printf("step %.0f %.0f %.6f\n", rate, mains, p.curve);
            // G1, G#1, A1, A#1, B1, C2.
            for (double hz : {48.9994, 51.9131, 55.0, 58.2705, 61.7354, 65.4064}) {
                double db = 0;
                for (int s = 0; s < 8; ++s) db = p.second(hz, 0.5, false);
                if (std::isnan(db)) return 4;
                std::printf("bass %.0f %.0f %.4f %.6f %.6f\n", rate, mains, hz, p.notch, db);
            }
            const double folded = rate / std::round(rate / 1000.0);
            for (double hz : {folded + mains, folded - mains, folded + mains + 0.6, 2 * folded - mains - 0.2, 10 * folded + mains, 1000.0 + mains}) {
                float loudest = 0;
                for (int s = 0; s < 7; ++s) {
                    if (std::isnan(p.second(hz, 0.5, false))) return 5;
                    if (s > 0) loudest = std::fmax(loudest, (float)p.confidence);  // the first second still has the end of the last tone in it
                }
                std::printf("fold %.0f %.0f %.4f %.6f %.6f\n", rate, mains, hz, p.notch, loudest);
            }
            double db = 0;
            for (int s = 0; s < 8; ++s) db = p.second(mains + 0.5, 0.02, false);
            std::printf("back %.0f %.0f %.6f %.6f\n", rate, mains, p.notch, db);
        }
    }
    return 0;
}
