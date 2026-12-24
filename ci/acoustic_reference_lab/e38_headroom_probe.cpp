// E38 S42 (G167, G168): the Output headroom estimate against the peak the production graph renders, acoustic reference-lab
// probe (eight standard rates).
//
// way    Two programmes with their own trims (OUTPUT_GAIN) feed one crossover output (ROUTE, then XOVER with a trim and a +6 dB
//        peak at 1 kHz); a Quiet Zone feed of full scale adds to it at -12 dB. All tones are 1 kHz, in phase.
// silent A room treatment plays on a side whose own programme is off. The other side's EQ peaks (+12 dB) at 1,200 Hz, above the
//        1,000 Hz where the design check stops and below the treatment's upper limit.
// narrow (E38 S45, G173) A narrow +12 dB Equalizer boost halfway between two points of the estimate's 1/48-octave grid.
// Lines: way <rate> <case> <estimate dB> <rendered dB>
//        silent <rate> <tone Hz> <estimate dB> <rendered dB>
//        narrow <rate> <Hz> <Q> <estimate dB> <rendered dB at that frequency>
// The Python driver holds the independent model and the limits.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "n60/headroom.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const float kGains[3][2] = {{1.0f, 1.0f}, {0.5f, 1.0f}, {0.0f, 0.25f}};  // the two programmes' trims

static n60_stage_desc graphStage(uint32_t kind, uint32_t id, uint32_t lane, uint64_t mask, const std::vector<float> &p) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneA = lane;
    s.laneMask = mask;
    s.params = p.data();
    s.paramCount = (uint32_t)p.size();
    return s;
}

static n60_headroom_stage modelStage(uint32_t kind, const std::vector<float> &p) {
    n60_headroom_stage s{};
    s.kind = kind;
    s.param_count = (uint32_t)p.size();
    s.params = p.data();
    return s;
}

static n60_headroom_output modelOutput(double rate, const std::vector<n60_headroom_path> &paths, const std::vector<n60_headroom_stage> &tail) {
    n60_headroom_output o{};
    o.struct_size = sizeof o;
    o.sample_rate = rate;
    o.strict = 1;
    o.path_count = (uint32_t)paths.size();
    o.paths = paths.empty() ? nullptr : paths.data();
    o.tail_stage_count = (uint32_t)tail.size();
    o.tail_stages = tail.empty() ? nullptr : tail.data();
    return o;
}

// Peak of `lane` over the last 50 ms, in dB of the tone's own peak; channel c plays the tone when bit c of `on` is set.
static bool render(double rate, const std::vector<n60_stage_desc> &stages, uint32_t channels, uint32_t on, uint32_t lane, double hz,
                   double seconds, double *db) {
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 256;
    d.inputChannels = d.outputChannels = channels;
    d.stages = stages.data();
    d.stageCount = (uint32_t)stages.size();
    n60_graph *g = nullptr;
    if (n60_graph_build(&d, &g) != N60_STATUS_OK) return false;
    std::vector<float> tone(256), none(256, 0.0f);
    std::vector<std::vector<float>> out(channels, std::vector<float>(256));
    const size_t blocks = (size_t)(rate * seconds / 256), tail = (size_t)(rate * 0.05 / 256) + 1;
    const double amplitude = 0.05;
    double peak = 0;
    for (size_t b = 0; b < blocks; ++b) {
        for (size_t i = 0; i < 256; ++i) tone[i] = (float)(amplitude * std::sin(2.0 * M_PI * hz * (double)(b * 256 + i) / rate));
        const float *ip[4];
        float *op[4];
        for (uint32_t c = 0; c < channels; ++c) {
            ip[c] = (on >> c) & 1u ? tone.data() : none.data();
            op[c] = out[c].data();
        }
        n60_graph_process(g, ip, op, 256);
        if (b + tail >= blocks) for (float v : out[lane]) peak = std::max(peak, (double)std::fabs(v));
    }
    n60_graph_retire(g);
    *db = 20.0 * std::log10(peak / amplitude + 1e-10);
    return true;
}

static int way(double rate) {
    for (int k = 0; k < 3; ++k) {
        const std::vector<float> g0 = {kGains[k][0]}, g1 = {kGains[k][1]};
        std::vector<float> route(16, 0.0f), xover = {3, 0, 20, 3, 0, 20000, -3, 0, 0, 0, 0, 0, 0, 1, 0, 1000, 6, 1};
        for (int e = 0; e < 8; ++e) route[2 * e] = -1;
        route[0] = 0; route[1] = 0.6f; route[2] = 1; route[3] = 0.5f;
        const std::vector<float> inject = {3, 1, -12};
        const std::vector<n60_stage_desc> stages = {
            graphStage(N60_STAGE_OUTPUT_GAIN, 1, 0, 0, g0), graphStage(N60_STAGE_OUTPUT_GAIN, 2, 1, 0, g1),
            graphStage(N60_STAGE_ROUTE, 3, 0, 1u << 2, route), graphStage(N60_STAGE_XOVER, 4, 2, 0, xover),
            graphStage(N60_STAGE_ANC_INJECT, 5, 2, 0, inject)};
        double rendered = 0;
        if (!render(rate, stages, 4, 0b1011, 2, 1000, 0.3, &rendered)) return 2;

        const std::vector<float> r0 = {0.6f}, r1 = {0.5f}, trim = {(float)std::pow(10.0, -3.0 / 20)}, eq = {0, 1000, 6, 1};
        const std::vector<n60_headroom_stage> a = {modelStage(N60_HEADROOM_STAGE_GAIN, g0), modelStage(N60_HEADROOM_STAGE_GAIN, r0)},
                                              b = {modelStage(N60_HEADROOM_STAGE_GAIN, g1), modelStage(N60_HEADROOM_STAGE_GAIN, r1)},
                                              after = {modelStage(N60_HEADROOM_STAGE_GAIN, trim), modelStage(N60_HEADROOM_STAGE_PEQ, eq)};
        const std::vector<n60_headroom_path> paths = {{N60_HEADROOM_COMBINE_COHERENT, 2, a.data()}, {N60_HEADROOM_COMBINE_COHERENT, 2, b.data()}};
        const n60_headroom_output own = modelOutput(rate, paths, after);
        n60_headroom_injection x{};
        x.struct_size = sizeof x;
        x.level = std::pow(10.0, -12.0 / 20);
        x.own_feed = -1;
        n60_headroom_injected_result r{};
        r.struct_size = sizeof r;
        if (n60_headroom_evaluate_injected(rate, &own, &x, 0, 0, &r) != N60_HEADROOM_OK) return 3;
        std::printf("way %.0f %d %.6f %.6f\n", rate, k, r.peak_gain_db, rendered);
    }
    return 0;
}

static int silent(double rate) {
    const float D = rate <= 48000 ? 16.0f : rate <= 96000 ? 32.0f : rate <= 192000 ? 64.0f : 128.0f;
    // Source 1's correction is made from source 0 alone: 0.5 - 0.5 z^-1 at the low rate, which rises with frequency.
    const std::vector<float> mimo = {D, 2, 2, 40, 1, 0, 0, 0, 10, 10, 0, 0, 0, 0, 0.5f, -0.5f, 0, 0}, eq = {0, 1200, 12, 4};
    const std::vector<n60_stage_desc> stages = {graphStage(N60_STAGE_PEQ, 1, 0, 0, eq), graphStage(N60_STAGE_MIMO, 2, 0, 3, mimo)};
    std::vector<double> weights(N60_HEADROOM_MIMO_MAX_ROWS * 3);
    uint32_t rows = 0;
    double maxHz = 0;
    if (n60_headroom_mimo_weights(rate, mimo.data(), (uint32_t)mimo.size(), 1, weights.data(), (uint32_t)weights.size(), &rows, &maxHz) != N60_HEADROOM_OK) return 4;
    const std::vector<n60_headroom_stage> chain = {modelStage(N60_HEADROOM_STAGE_PEQ, eq)};
    const std::vector<n60_headroom_path> paths = {{N60_HEADROOM_COMBINE_COHERENT, 1, chain.data()}};
    const n60_headroom_output feeds[2] = {modelOutput(rate, paths, {}), modelOutput(rate, {}, {})};
    n60_headroom_injection x{};
    x.struct_size = sizeof x;
    x.feed_count = 2;
    x.feeds = feeds;
    x.own_feed = -1;
    x.weight_rows = rows;
    x.weights = weights.data();
    x.feed_max_hz = maxHz;
    n60_headroom_injected_result r{};
    r.struct_size = sizeof r;
    if (n60_headroom_evaluate_injected(rate, nullptr, &x, 0, 0, &r) != N60_HEADROOM_OK) return 5;
    for (double hz : {300.0, 600.0, 900.0, 1050.0, 1200.0, 1350.0, 1600.0}) {  // the treatment fades in over 3 s
        double rendered = 0;
        if (!render(rate, stages, 2, 1, 1, hz, 3.3, &rendered)) return 6;
        std::printf("silent %.0f %.0f %.6f %.6f\n", rate, hz, r.peak_gain_db, rendered);
    }
    return 0;
}

static int narrow(double rate) {
    for (double near : {100.0, 1000.0, 5000.0}) {
        // The band and the tone sit on the same float frequency, 0.5 of a grid step from either neighbour.
        const float hz = (float)(N60_HEADROOM_MIN_HZ * std::exp2((std::floor(48.0 * std::log2(near / N60_HEADROOM_MIN_HZ)) + 0.5) / 48.0));
        for (float q : {4.0f, 10.0f, 20.0f}) {
            const std::vector<float> eq = {0, hz, 12, q};
            const std::vector<n60_stage_desc> stages = {graphStage(N60_STAGE_PEQ, 1, 0, 0, eq)};
            double rendered = 0;
            if (!render(rate, stages, 1, 1, 0, hz, 1.2, &rendered)) return 7;
            const std::vector<n60_headroom_stage> chain = {modelStage(N60_HEADROOM_STAGE_PEQ, eq)};
            const std::vector<n60_headroom_path> paths = {{N60_HEADROOM_COMBINE_COHERENT, 1, chain.data()}};
            const n60_headroom_output own = modelOutput(rate, paths, {});
            n60_headroom_result r{};
            r.struct_size = sizeof r;
            if (n60_headroom_evaluate(&own, &r) != N60_HEADROOM_OK) return 8;
            std::printf("narrow %.0f %.6f %.0f %.6f %.6f\n", rate, (double)hz, (double)q, r.peak_gain_db, rendered);
        }
    }
    return 0;
}

int main() {
    for (double rate : kRates) {
        if (const int rc = way(rate)) return rc;
        if (const int rc = silent(rate)) return rc;
        if (const int rc = narrow(rate)) return rc;
    }
    return 0;
}
