// E6 S3: the realtime call never allocates or frees. Replaces the global allocation
// functions with counting versions, arms the counters around n60_graph_process only
// (including the block that adopts a new snapshot, drains the mailbox and hands the
// old snapshot to the retire queue), and requires both counts to stay zero.
// Control-thread calls (build, publish, post, collect) are allowed to allocate.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <initializer_list>
#include <new>

#include "n60/graph.h"
#include "n60/head_tracked_binaural_runtime.h"
#include "n60/headphone_dsp.h"
#include "n60/loudness_capture.h"
#include "n60/measure.h"
#include "n60/speaker_driver_processing.h"
#include "upmix/upmix.hpp"

static std::atomic<bool> armed{false};
static std::atomic<long> allocs{0};
static std::atomic<long> frees{0};

static void *countedAlloc(std::size_t n) {
    if (armed.load()) allocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
static void countedFree(void *p) {
    if (p != nullptr && armed.load()) frees.fetch_add(1);
    std::free(p);
}

void *operator new(std::size_t n) { return countedAlloc(n); }
void *operator new[](std::size_t n) { return countedAlloc(n); }
void *operator new(std::size_t n, const std::nothrow_t &) noexcept { return countedAlloc(n); }
void *operator new[](std::size_t n, const std::nothrow_t &) noexcept { return countedAlloc(n); }
void operator delete(void *p) noexcept { countedFree(p); }
void operator delete[](void *p) noexcept { countedFree(p); }
void operator delete(void *p, std::size_t) noexcept { countedFree(p); }
void operator delete[](void *p, std::size_t) noexcept { countedFree(p); }
void operator delete(void *p, const std::nothrow_t &) noexcept { countedFree(p); }
void operator delete[](void *p, const std::nothrow_t &) noexcept { countedFree(p); }

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static n60_stage_desc stage(uint32_t kind, uint32_t id, uint32_t lane, const float *p, uint32_t np, uint32_t cap = 0,
                            uint32_t laneB = 0) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneA = lane;
    s.laneB = laneB;
    s.capacityFrames = cap;
    s.params = p;
    s.paramCount = np;
    return s;
}

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float gain = 0.8f, gain2 = 1.2f, delay = 40;
        const float peq[8] = {0, static_cast<float>(1000 * rate / 48000), 6, 1, 1, static_cast<float>(200 * rate / 48000), -3, 0.7f};
        n60_stage_desc a[8] = {
            stage(N60_STAGE_SANITISE, 1, N60_LANE_ALL, nullptr, 0),
            stage(N60_STAGE_METER_IN, 2, N60_LANE_ALL, nullptr, 0),
            stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, &gain, 1),
            stage(N60_STAGE_MS_ENCODE, 4, 0, nullptr, 0, 0, 1),
            stage(N60_STAGE_PEQ, 5, N60_LANE_ALL, peq, 8),
            stage(N60_STAGE_MS_DECODE, 6, 0, nullptr, 0, 0, 1),
            stage(N60_STAGE_METER_OUT, 7, N60_LANE_ALL, nullptr, 0),
            stage(N60_STAGE_DELAY, 8, N60_LANE_ALL, &delay, 1, 256),
        };
        n60_stage_desc b[3] = {a[0], stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, &gain2, 1), a[7]};
        n60_graph_desc da{}, db{};
        da.structSize = db.structSize = sizeof da;
        da.abiVersion = db.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = 2;
        da.stages = a;
        da.stageCount = 8;
        db.stages = b;
        db.stageCount = 3;

        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build");
        n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0};
        CHECK(n60_graph_set_rebuild_options(g, &instant) == N60_STATUS_OK, "instant swaps");
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.1f * std::sin(0.05f * i); r[i] = 0.1f * std::cos(0.07f * i); }
        l[3] = NAN;
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};

        long swaps = 0;
        for (int round = 0; round < 40; round++) {
            n60_graph_desc &d = (round & 1) ? db : da;
            CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish");           // allocates: control thread
            n60_param_record rec[2] = {{3, 0, 0.5f + 0.01f * round, 0}, {8, 0, static_cast<float>(round), 0}};
            CHECK(n60_graph_post_params(g, rec, 2) == N60_STATUS_OK, "post");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status st = n60_graph_process(g, in, out, N);                      // adopt + drain + render
            for (int k = 0; k < 4; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 1 + 100 * k));
            armed = false;
            CHECK(st == N60_STATUS_OK, "process");
            CHECK(allocs == 0 && frees == 0, "rate %.0f round %d: realtime call allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
            swaps += n60_graph_collect(g);
        }
        CHECK(swaps == 40, "every swap retired a snapshot (%ld)", swaps);
        n60_graph_retire(g);
    }

    // E6 S12b: IMAGE and DEESS with every part on, live edits that redesign the filters (corner and band changes, mode
    // changes, enable and disable edges) between blocks: the realtime call allocates and frees nothing.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float img[8] = {1, 1, 0, 200, 4000, 0.5f, 1.5f, 1.5f};
        const float dee[12] = {1, 3500, -3, 1, 6500, -30, 6, -12, 2, 1, 50, 0};
        n60_stage_desc st[2] = {stage(N60_STAGE_IMAGE, 1, 0, img, 8, 0, 1), stage(N60_STAGE_DEESS, 2, 0, dee, 12, 0, 1)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 2;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build image");
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.3f * std::sin(0.9f * i); r[i] = 0.3f * std::cos(1.1f * i); }
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};
        for (int round = 0; round < 30; round++) {
            n60_param_record rec[6] = {{1, 0, static_cast<float>(round % 3), 0},
                                       {1, 3, 100.0f + 10.0f * round, 0},
                                       {1, 1, static_cast<float>((round / 2) & 1), 0},
                                       {2, 1, 2000.0f + 100.0f * round, 0},
                                       {2, 4, 3000.0f + 100.0f * round, 0},
                                       {2, 3, static_cast<float>((round / 3) & 1), 0}};
            CHECK(n60_graph_post_params(g, rec, 6) == N60_STATUS_OK, "post image");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process image");
            CHECK(allocs == 0 && frees == 0, "image rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }

    // E23 S7a (ABI v54): the overload shed. Shed and restore records on the image and de-ess pair and on a denoiser (ring of its
    // FFT size, profile held across a restore), reversed mid-fade, and republishes that keep the stages shed (ring carry) or
    // bring one back running (reset at adopt): neither the blocks nor the adopt allocate or free.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float img[8] = {1, 1, 0, 200, 4000, 0.5f, 1.5f, 1.5f};
        const float dee[12] = {1, 3500, -3, 1, 6500, -30, 6, -12, 2, 1, 50, 0};
        const float dn[9] = {1, 0, 0, -60, 0, 0, 0, 0, 0};
        n60_stage_desc st[3] = {stage(N60_STAGE_DENOISER, 3, N60_LANE_ALL, dn, 9), stage(N60_STAGE_IMAGE, 1, 0, img, 8, 0, 1),
                                stage(N60_STAGE_DEESS, 2, 0, dee, 12, 0, 1)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 3;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build shed");
        n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0};
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.3f * std::sin(0.9f * i); r[i] = 0.3f * std::cos(1.1f * i); }
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};
        for (int round = 0; round < 24; round++) {
            const float v = static_cast<float>(round & 1);
            if (round % 6 == 5) {  // republish: every stage flagged shed, or (every 12th) none, so a shed twin's stage resets
                for (n60_stage_desc &x : st) x.flags = (round % 12 == 5) ? N60_STAGE_FLAG_SHED : 0u;
                CHECK(n60_graph_set_rebuild_options(g, &instant) == N60_STATUS_OK, "instant");
                CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish shed");
            }
            n60_param_record rec[3] = {{1, N60_PARAM_SHED, v, 0}, {2, N60_PARAM_SHED, v, 0}, {3, N60_PARAM_SHED, v, 0}};
            CHECK(n60_graph_post_params(g, rec, 3) == N60_STATUS_OK, "post shed");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 6; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process shed");
            CHECK(allocs == 0 && frees == 0, "shed rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }

    // E6 S12c: LOUDNESS with every part on, live edits that redesign the filters (strength, band edges, windows, enable
    // edges, per-band mode, master gain) between blocks: the realtime call allocates and frees nothing.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float ld[32] = {1, 1, -20, 10, 0.5f, 2, 1, 0.6f, 1, 1, 80, 12, 3, 0.5f,
                              1, 1, 1000, 5000, 3, 6, 9, 200, 80, 600, -60, 3, 7, 12, 800, 0.1f, 0.5f, 0.3f};
        n60_stage_desc st[1] = {stage(N60_STAGE_LOUDNESS, 1, 0, ld, 32, 0, 1)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 1;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build loudness");
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.3f * std::sin(0.05f * i); r[i] = 0.3f * std::cos(0.07f * i); }
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};
        for (int round = 0; round < 30; round++) {
            n60_param_record rec[8] = {{1, 7, 0.1f + 0.02f * round, 0},
                                       {1, 16, 400.0f + 20.0f * round, 0},
                                       {1, 28, 400.0f + 20.0f * round, 0},
                                       {1, 6, static_cast<float>((round / 2) & 1), 0},
                                       {1, 8, static_cast<float>((round / 3) & 1), 0},
                                       {1, 13, 0.02f + 0.03f * round, 0},
                                       {1, 4, 0.5f + 0.1f * round, 0},
                                       {1, 14, static_cast<float>((round / 4) & 1), 0}};
            CHECK(n60_graph_post_params(g, rec, 8) == N60_STATUS_OK, "post loudness");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process loudness");
            CHECK(allocs == 0 && frees == 0, "loudness rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }

    // E33 S13 (ABI v45): a 5.1 graph with the LFE excluded from the compressor and expander detectors and the centre-aware
    // leveler, with live edits between blocks: the realtime call allocates and frees nothing.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float ld[33] = {0, 0, -20, 10, 1, 3, 0, 0.5f, 0, 0, 80, 12, 3, 1,
                              1, 0, 300, 3500, 6, 3, 9, 200, 80, 600, -60, 3, 7, 12, 800, 0.1f, 0.5f, 0.3f, 3};
        const float cp[17] = {-30, 4, 0, 1, 50, 0, 0, 0, 0, 1, 100, 100, 0, 50, 0, 0, 4};
        const float ex[16] = {-30, 3, -24, 1, 50, 1, 0, 0, 0, 50, 0, 100, 0, 0, 0, 4};
        n60_stage_desc st[3] = {stage(N60_STAGE_LOUDNESS, 1, 0, ld, 33, 0, 1), stage(N60_STAGE_COMPRESSOR, 2, N60_LANE_ALL, cp, 17),
                                stage(N60_STAGE_EXPANDER, 3, N60_LANE_ALL, ex, 16)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 6;
        d.stages = st;
        d.stageCount = 3;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build surround detector");
        static float buf[6][N], obuf[6][N];
        const float *in[6];
        float *out[6];
        for (int c = 0; c < 6; c++) {
            for (uint32_t i = 0; i < N; i++) buf[c][i] = 0.2f * std::sin(0.03f * (c + 1) * i);
            in[c] = buf[c];
            out[c] = obuf[c];
        }
        for (int round = 0; round < 20; round++) {
            n60_param_record rec[3] = {{1, 24, -70.0f + 2.0f * round, 0}, {2, 0, -40.0f + round, 0}, {3, 0, -40.0f + round, 0}};
            CHECK(n60_graph_post_params(g, rec, 3) == N60_STATUS_OK, "post surround detector");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process surround detector");
            CHECK(allocs == 0 && frees == 0, "surround detector rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }

    // E33 S14 (ABI v46): the limiter with auto release (word 7: attack cap, rate-based factor, auto release), live edits
    // between blocks and the readback of the effective release: the realtime call allocates and frees nothing.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float pr[8] = {1, -12, 1, 100, 2, 1, 1, 7};
        n60_stage_desc st[1] = {stage(N60_STAGE_PROTECTION, 1, N60_LANE_ALL, pr, 8)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 1;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build auto release limiter");
        static float buf[2][N], obuf[2][N];
        const float *in[2] = {buf[0], buf[1]};
        float *out[2] = {obuf[0], obuf[1]};
        for (int c = 0; c < 2; c++) {
            for (uint32_t i = 0; i < N; i++) buf[c][i] = 0.8f * std::sin(0.02f * (c + 1) * i);
        }
        for (int round = 0; round < 20; round++) {
            n60_param_record rec[1] = {{1, 1, -12.0f + 0.1f * round, 0}};
            CHECK(n60_graph_post_params(g, rec, 1) == N60_STATUS_OK, "post auto release limiter");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process auto release limiter");
            CHECK(allocs == 0 && frees == 0, "auto release rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }

    // E6 S12d: MULTIBAND with live edits that redesign the crossover, sidechain filters and poles between blocks, plus
    // enable edges (park and wake): the realtime call allocates and frees nothing.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        float mb[29] = {1, 120, 2500, 1, 0, -30, -26, -28, 4, 3, 6, 10, 5, 2, 120, 80, 60, 6, 4, 0, 60, 0, 120, 0, 1, 0, 1, 0, 1};
        n60_stage_desc st[1] = {stage(N60_STAGE_MULTIBAND, 1, 0, mb, 29, 0, 1)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 1;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build multiband");
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.5f * std::sin(0.05f * i); r[i] = 0.5f * std::cos(0.07f * i); }
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};
        for (int round = 0; round < 30; round++) {
            n60_param_record rec[8] = {{1, 1, 60.0f + 5.0f * round, 0},
                                       {1, 2, 1500.0f + 100.0f * round, 0},
                                       {1, 20, static_cast<float>(10 * (round % 7)), 0},
                                       {1, 11, 1.0f + round, 0},
                                       {1, 15, 20.0f + 10.0f * round, 0},
                                       {1, 26, static_cast<float>(round & 1), 0},
                                       {1, 0, static_cast<float>((round / 3) % 2), 0},
                                       {1, 5, -40.0f + round, 0}};
            CHECK(n60_graph_post_params(g, rec, 8) == N60_STATUS_OK, "post multiband");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process multiband");
            CHECK(allocs == 0 && frees == 0, "multiband rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }

    // E28 S7d (G34, G37, G40): the compressor (16 values), expander (13) and multiband (43) extras, with live edits of
    // mix, link, detector, window, listen, solo and bypass between blocks, a lookahead ring and a non-finite burst:
    // the realtime call allocates and frees nothing.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        float comp[16] = {-30, 4, 6, 1, 100, 3, 0, 1, 80, 1, 50, 0, 1, 80, 240, 0};
        float expa[14] = {-50, 2, -30, 2, 80, 1, 50, 6, 1, 60, 80, 50, 0, 240};  // ABI v41: with a lookahead ring
        float mb[43] = {1, 120, 2500, 0, 0, -30, -30, -30, 4, 4, 4, 5, 5, 5, 100, 100, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 50, 240};
        // Stage order is the core's rank order: the multiband sits before the compressor and expander.
        n60_stage_desc st[3] = {stage(N60_STAGE_MULTIBAND, 3, 0, mb, 43, 0, 1),
                                stage(N60_STAGE_COMPRESSOR, 1, N60_LANE_ALL, comp, 16),
                                stage(N60_STAGE_EXPANDER, 2, N60_LANE_ALL, expa, 14)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 3;
        n60_graph *g = nullptr;
        { const n60_status bs = n60_graph_build(&d, &g); CHECK(bs == N60_STATUS_OK, "build dynamics extras (status %d)", static_cast<int>(bs)); }
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.5f * std::sin(0.05f * i); r[i] = 0.5f * std::cos(0.07f * i); }
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};
        for (int round = 0; round < 30; round++) {
            if (round == 12) { l[100] = std::nanf(""); r[300] = INFINITY; }  // a non-finite burst: sanitised, still no allocation
            if (round == 13) { l[100] = 0.1f; r[300] = 0.1f; }
            n60_param_record rec[12] = {{1, 10, static_cast<float>(10 * (round % 11)), 0},
                                        {1, 11, static_cast<float>(25 * (round % 5)), 0},
                                        {1, 12, static_cast<float>(round & 1), 0},
                                        {1, 13, 5.0f + 7.0f * static_cast<float>(round % 20), 0},
                                        {1, 15, static_cast<float>(round % 3), 0},
                                        {2, 12, static_cast<float>((round / 2) % 3), 0},
                                        {2, 7, static_cast<float>(round % 25), 0},
                                        {3, static_cast<uint32_t>(32 + (round % 3)), static_cast<float>((round / 3) & 1), 0},
                                        {3, static_cast<uint32_t>(35 + ((round + 1) % 3)), static_cast<float>((round / 4) % 3), 0},
                                        {3, static_cast<uint32_t>(29 + (round % 3)), static_cast<float>((round / 5) & 1), 0},
                                        {3, static_cast<uint32_t>(38 + (round % 3)), static_cast<float>(round & 1), 0},
                                        {3, 41, 5.0f + 6.0f * static_cast<float>(round % 30), 0}};
            CHECK(n60_graph_post_params(g, rec, 12) == N60_STATUS_OK, "post dynamics extras");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process dynamics extras");
            CHECK(allocs == 0 && frees == 0, "dynamics extras rate %.0f round %d: allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }

    // S4 stages: denoiser, dynamic EQ, FIR, compressor and expander on four lanes, with
    // lane masks, published, edited live and rendered with blocks that straddle FFT frames.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float dn[9] = {2, 0, 1, -30, 1, 100, 4000, 1, 1};
        float band[16] = {1, 0, 1000, 1, 0, -30, 4, -24, 10, 10, 0, -60, 1, 0, 1, 20};
        band[2] = static_cast<float>(1000 * rate / 48000);
        float comp[10] = {-20, 4, 6, 1, 100, 0, 0, 1, 80, 1};
        const float exp6[6] = {-50, 2, -30, 1, 100, 0};
        float taps[700];
        for (int i = 0; i < 700; i++) taps[i] = 0.001f * static_cast<float>(std::sin(0.1 * i));
        n60_stage_desc a[5] = {
            stage(N60_STAGE_DENOISER, 1, 0, dn, 9),
            stage(N60_STAGE_DYN_EQ, 2, N60_LANE_ALL, band, 16),
            stage(N60_STAGE_FIR, 3, 0, taps, 700, 5),
            stage(N60_STAGE_COMPRESSOR, 4, 0, comp, 10),
            stage(N60_STAGE_EXPANDER, 5, N60_LANE_ALL, exp6, 6),
        };
        a[2].laneMask = 0x5; a[2].laneA = 0;
        a[3].laneMask = 0xB; a[3].laneA = 0;
        n60_stage_desc b[2] = {a[3], a[4]};
        n60_graph_desc da{}, db{};
        da.structSize = db.structSize = sizeof da;
        da.abiVersion = db.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = 4;
        da.stages = a; da.stageCount = 5;
        db.stages = b; db.stageCount = 2;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build S4 graph at %.0f", rate);
        { n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0}; n60_graph_set_rebuild_options(g, &instant); }
        static float buf[4][N], obuf[4][N];
        const float *in[4];
        float *out[4];
        for (int c = 0; c < 4; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        uint32_t seed = 7;
        for (int round = 0; round < 24; round++) {
            n60_graph_desc &d = (round % 8 == 7) ? db : da;
            CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish S4");
            n60_param_record rec[3] = {{4, 0, -30.0f + round, 0}, {1, 3, -60.0f + round, 0}, {2, 4, -10.0f, 0}};
            n60_status ps = n60_graph_post_params(g, rec, (round % 8 == 7) ? 1 : 3);
            CHECK(ps == N60_STATUS_OK, "post S4 (%d)", ps);
            for (int c = 0; c < 4; c++) {
                for (uint32_t i = 0; i < N; i++) {
                    seed = seed * 1664525u + 1013904223u;
                    buf[c][i] = 0.2f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                }
            }
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status st = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 4; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 1 + 100 * k));
            armed = false;
            CHECK(st == N60_STATUS_OK, "process S4");
            CHECK(allocs == 0 && frees == 0, "rate %.0f S4 round %d: realtime call allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // E6 S8d: the shapes the stereo translator emits: a two-lane denoiser (all tunings and
    // qualities, a Reset command) before a dual-mono dynamic EQ with a tilt band, edited live.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const int qualities[3] = {0, 1, 2};
        for (int quality : qualities) {
            float dn[9] = {static_cast<float>(quality + 1), static_cast<float>(quality), 0.9f, -45, 1, 0, 400, 2, 3};
            float bands[1 + 3 * 15] = {0};
            const float b0[15] = {0, 1000, 1.4f, -2, -40, 4, -12, 5, 80, 0, -30, 2, 6, 0, 50};
            const float b1[15] = {1, 250, 0.8f, 1, -20, 2, -6, 10, 200, 2, -18, 3, 6, 1, 40};
            const float b2[15] = {5, 1700, 1.0f, 0, -35, 3, -9, 8, 120, 0, -30, 2, 6, 0, 50};
            std::memcpy(bands + 1, b0, sizeof b0);
            std::memcpy(bands + 16, b1, sizeof b1);
            std::memcpy(bands + 31, b2, sizeof b2);
            n60_stage_desc a[2] = {
                stage(N60_STAGE_DENOISER, 1, 0, dn, 9),
                stage(N60_STAGE_DYN_EQ, 2, 0, bands, 46),
            };
            a[0].laneMask = a[1].laneMask = 0x3;
            n60_graph_desc da{};
            da.structSize = sizeof da;
            da.abiVersion = N60_GRAPH_ABI_VERSION;
            da.sampleRate = rate;
            da.maxBlockFrames = N;
            da.inputChannels = da.outputChannels = 2;
            da.stages = a; da.stageCount = 2;
            n60_graph *g = nullptr;
            CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build S8d graph at %.0f q%d", rate, quality);
            if (g == nullptr) continue;
            static float buf[2][N], obuf[2][N];
            const float *in[2] = {buf[0], buf[1]};
            float *out[2] = {obuf[0], obuf[1]};
            uint32_t seed = 11;
            for (int round = 0; round < 12; round++) {
                CHECK(n60_graph_publish(g, &da) == N60_STATUS_OK, "publish S8d");
                n60_param_record rec[2] = {{2, 5, -30.0f + round, 0}, {1, 2, 0.5f + 0.03f * round, 0}};
                CHECK(n60_graph_post_params(g, rec, 2) == N60_STATUS_OK, "post S8d");
                for (int c = 0; c < 2; c++) {
                    for (uint32_t i = 0; i < N; i++) {
                        seed = seed * 1664525u + 1013904223u;
                        buf[c][i] = 0.2f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                    }
                }
                allocs = 0;
                frees = 0;
                armed = true;
                n60_status st = n60_graph_process(g, in, out, N);
                for (int k = 0; k < 4; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 1 + 100 * k));
                armed = false;
                // ABI v9 profile carry: the hand-over export and import are bounded copies on the realtime thread.
                static n60_denoiser_state ds;
                allocs = 0;
                frees = 0;
                armed = true;
                (void)n60_graph_denoiser_export(g, &ds);
                n60_graph_denoiser_import(g, &ds);
                armed = false;
                CHECK(allocs == 0 && frees == 0, "rate %.0f S8d q%d round %d: profile export/import allocated %ld / freed %ld",
                      rate, quality, round, allocs.load(), frees.load());
                CHECK(st == N60_STATUS_OK, "process S8d");
                CHECK(allocs == 0 && frees == 0, "rate %.0f S8d q%d round %d: realtime call allocated %ld / freed %ld",
                      rate, quality, round, allocs.load(), frees.load());
                n60_graph_collect(g);
            }
            // The denoiser switched off (parked profile) and back on, a quality change, all under the counter.
            for (int phase = 0; phase < 4; phase++) {
                n60_stage_desc only[1] = {a[1]};
                n60_graph_desc dp = da;
                if (phase == 0 || phase == 2) {
                    dp.stages = only; dp.stageCount = 1;
                    dp.parkFftSize = 1024u << quality; dp.parkRevision = static_cast<uint32_t>(phase); dp.parkCommand = phase == 2 ? 2u : 0u;
                }
                CHECK(n60_graph_publish(g, &dp) == N60_STATUS_OK, "publish park phase %d", phase);
                allocs = 0;
                frees = 0;
                armed = true;
                n60_status st = N60_STATUS_OK;
                for (int k = 0; k < 8; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, N));
                armed = false;
                CHECK(st == N60_STATUS_OK, "process park phase");
                CHECK(allocs == 0 && frees == 0, "rate %.0f S8d q%d park phase %d: realtime call allocated %ld / freed %ld",
                      rate, quality, phase, allocs.load(), frees.load());
                n60_graph_collect(g);
            }
            n60_graph_retire(g);
        }
    }
    // S5 system stages: every ABI v4 stage on four lanes, published, edited live and rendered.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float bm[9] = {80, 0, 2, 3, 120, 0, 0, 0, 0};
        // E4 S30c (G9): the same stage with the live section trailer (n = 17), so the audio callback's zero-allocation
        // check covers the 20-section path and its crossfades.
        float ambT[62] = {3, 100, 0, 1, 1000, 1, 1, 8000, 0, 1, 17};
        for (int k = 0; k < 17; k++) {
            ambT[11 + 3 * k] = 200.0f * std::pow(2.0f, static_cast<float>(k) / 3.0f);
            ambT[12 + 3 * k] = -1.0f - 0.2f * static_cast<float>(k % 4);
            ambT[13 + 3 * k] = 4.32f;
        }
        const float cf2[1] = {0.35f}, cf[1] = {0.2f}, ct[36] = {8, 2, 0.3f, 6, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0}, og[1] = {0.9f};
        const float hp[11] = {-1, 0.5f, 45, 0.09f, 700, 0, 0, 0, 0, 0, 0};
        const float gate[5] = {-90, 6, 10, 5, 5};
        float gp[28] = {-1, -1, 3, 2, 6, 6, 3, 0.9f, -60, 0.005f, 0, 0};
        for (int i = 12; i < 28; i++) gp[i] = -100;
        const float inj[3] = {3, 0, 0}, prot[7] = {1, -1, 1, 50, 5, 1, 2}, mute[1] = {0}, cap[1] = {1};
        float taps[300];
        for (int i = 0; i < 300; i++) taps[i] = 0.002f * static_cast<float>(std::sin(0.2 * i));
        n60_stage_desc a[14] = {
            stage(N60_STAGE_BASS_MGMT, 1, 0, bm, 9),
            stage(N60_STAGE_ROOM_FIR, 2, 0, taps, 300),
            stage(N60_STAGE_AMBIENT, 3, N60_LANE_ALL, ambT, 62),
            stage(N60_STAGE_CROSSFEED, 4, 0, cf2, 1, 0, 1),  // ABI v55: was SYMMETRY (retired)
            stage(N60_STAGE_CROSSFEED, 5, 0, cf, 1, 0, 1),
            stage(N60_STAGE_CROSSTALK, 6, 0, ct, 36, 0, 1),
            stage(N60_STAGE_OUTPUT_GAIN, 7, 0, og, 1),
            stage(N60_STAGE_HEADPHONE, 8, 0, hp, 11, 0, 1),
            stage(N60_STAGE_PAUSE_GATE, 9, 0, gate, 5),
            stage(N60_STAGE_ANC_GUARD, 10, 2, gp, 28),
            stage(N60_STAGE_ANC_INJECT, 11, 0, inj, 3),
            stage(N60_STAGE_PROTECTION, 12, N60_LANE_ALL, prot, 7),
            stage(N60_STAGE_MUTE, 13, N60_LANE_ALL, mute, 1),
            stage(N60_STAGE_ANC_CAPTURE, 14, 0, cap, 1, 4096),
        };
        a[0].laneMask = 0x3; a[1].laneMask = 0x3; a[8].laneMask = 0xF; a[13].laneMask = 0xF;
        n60_stage_desc b[2] = {a[11], a[12]};
        n60_graph_desc da{}, db{};
        da.structSize = db.structSize = sizeof da;
        da.abiVersion = db.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = 4;
        da.stages = a; da.stageCount = 14;
        db.stages = b; db.stageCount = 2;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build S5 graph at %.0f", rate);
        { n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0}; n60_graph_set_rebuild_options(g, &instant); }
        if (g == nullptr) continue;
        static float buf[4][N], obuf[4][N];
        const float *in[4];
        float *out[4];
        for (int c = 0; c < 4; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        uint32_t seed = 11;
        for (int round = 0; round < 16; round++) {
            n60_graph_desc &d = (round % 8 == 7) ? db : da;
            CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish S5");
            n60_param_record rec[4] = {{1, 1, -3.0f + round * 0.1f, 0}, {4, 0, 0.02f * round, 0}, {12, 1, -2.0f, 0}, {9, 0, 0, 0}};
            n60_status ps = n60_graph_post_params(g, rec, (round % 8 == 7) ? 0 : 3);
            CHECK(ps == N60_STATUS_OK, "post S5 (%d)", ps);
            for (int c = 0; c < 4; c++) {
                for (uint32_t i = 0; i < N; i++) {
                    seed = seed * 1664525u + 1013904223u;
                    buf[c][i] = 0.3f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                }
            }
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status st = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 4; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 1 + 100 * k));
            armed = false;
            CHECK(st == N60_STATUS_OK, "process S5");
            CHECK(allocs == 0 && frees == 0, "rate %.0f S5 round %d: realtime call allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // S6: ramped live edits and the faded rebuild (warm-up, crossfade, completion, NaN cancel and CPU-budget
    // refusal) run entirely on preallocated state: no allocation or free anywhere in the callback.
    for (double rate : rates) {
        constexpr uint32_t N = 256;
        const float gain = 0.9f;
        const float peq[8] = {0, static_cast<float>(1000 * rate / 48000), 3, 1, 1, static_cast<float>(300 * rate / 48000), -2, 0.7f};
        float taps0[64] = {1.0f}, taps1[64] = {0};
        taps1[7] = 0.5f;
        const float delay = 20;
        const float inj[4] = {1, 1, -6, 3};
        n60_stage_desc a[6] = {
            stage(N60_STAGE_SANITISE, 1, N60_LANE_ALL, nullptr, 0),
            stage(N60_STAGE_GAIN, 2, N60_LANE_ALL, &gain, 1),
            stage(N60_STAGE_PEQ, 3, N60_LANE_ALL, peq, 8),
            stage(N60_STAGE_FIR, 4, N60_LANE_ALL, taps0, 64),
            stage(N60_STAGE_DELAY, 5, N60_LANE_ALL, &delay, 1, 300),
            stage(N60_STAGE_ANC_INJECT, 6, 0, inj, 4),
        };
        n60_stage_desc b[5] = {a[0], a[1], stage(N60_STAGE_FIR, 4, N60_LANE_ALL, taps1, 64), a[4], a[5]};
        n60_stage_desc nanb[2] = {a[1], a[4]};  // no sanitiser: NaN input reaches the output
        n60_graph_desc da{}, db{}, dn{};
        da.structSize = db.structSize = dn.structSize = sizeof da;
        da.abiVersion = db.abiVersion = dn.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = dn.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = dn.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = dn.inputChannels = dn.outputChannels = 2;
        da.stages = a; da.stageCount = 6;
        db.stages = b; db.stageCount = 5;
        dn.stages = nanb; dn.stageCount = 2;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build S6 graph at %.0f", rate);
        if (g == nullptr) continue;
        static float buf[2][N], obuf[2][N];
        const float *in[2];
        float *out[2];
        for (int c = 0; c < 2; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        uint32_t seed = 5;
        long blocks = 0;
        for (int round = 0; round < 12; round++) {
            const int kind = round % 4;  // 0 faded rebuild, 1 NaN cancel, 2 CPU refusal, 3 rebuild back to the full graph
            n60_rebuild_options o{sizeof o, 20.0f, kind == 2 ? 1e-7f : 0.0f, 0};
            CHECK(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options");
            n60_graph_desc &d = kind == 1 ? dn : (kind == 3 ? da : db);
            CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish S6");
            // S8d: the control thread drops the FIR history; the next realtime blocks must not allocate or clear.
            if (round % 3 == 0) n60_graph_invalidate_history(g);  // single-threaded test: control and render are the same thread
            for (int step = 0; step < 400; step++) {
                // Edits every block: PEQ gain and frequency, gain, delay.
                const n60_param_record rec[4] = {{3, 2, static_cast<float>((step % 11) - 5), 0},
                                                 {3, 1, static_cast<float>((200 + 37 * step) % 5000 + 100), 0},
                                                 {2, 0, 0.5f + 0.01f * static_cast<float>(step % 50), 0},
                                                 {5, 0, static_cast<float>(step % 200), 0}};
                if (kind == 0 || kind == 3) n60_graph_post_params(g, rec, 4);
                for (int c = 0; c < 2; c++) {
                    for (uint32_t i = 0; i < N; i++) {
                        seed = seed * 1664525u + 1013904223u;
                        buf[c][i] = 0.3f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                    }
                }
                if (kind == 1 && step == 1) buf[0][5] = NAN;
                allocs = 0;
                frees = 0;
                armed = true;
                n60_status st = n60_graph_process(g, in, out, N);
                armed = false;
                ++blocks;
                CHECK(st == N60_STATUS_OK, "process S6");
                CHECK(allocs == 0 && frees == 0, "rate %.0f S6 round %d step %d: realtime call allocated %ld / freed %ld", rate,
                      round, step, allocs.load(), frees.load());
                n60_rebuild_status rs{};
                rs.structSize = sizeof rs;
                n60_graph_get_rebuild_status(g, &rs);
                if (step > 2 && rs.state == 0) break;
            }
            n60_rebuild_status rs{};
            rs.structSize = sizeof rs;
            n60_graph_get_rebuild_status(g, &rs);
            CHECK(rs.state == 0, "round %d rebuild finished", round);
            CHECK(rs.lastResult == (kind == 1 ? 3u : (kind == 2 ? 2u : 1u)), "round %d result %u", round, rs.lastResult);
            n60_graph_collect(g);
            if (kind == 1 || kind == 2) {
                // The failed rebuild left the previous graph live; nothing else to undo.
                n60_rebuild_options off{sizeof off, 20.0f, 0.0f, 0};
                n60_graph_set_rebuild_options(g, &off);
            }
        }
        CHECK(blocks > 12, "S6 rounds ran");
        n60_graph_retire(g);
    }
    // S7: layouts and the binaural graph stage. Mode switches (5.1 speakers <-> binaural with three head
    // orientation sets) rebuild with the fade while the head yaw is posted every block; the callback
    // allocates and frees nothing, including the blocks that blend and fade orientation sets.
    for (double rate : rates) {
        constexpr uint32_t N = 200;
        n60_layout lay{};
        CHECK(n60_layout_standard(N60_LAYOUT_5_1, &lay) == N60_STATUS_OK, "5.1 layout");
        static float resp[3 * 6 * 2 * 300];
        uint32_t rng = 99;
        for (float &v : resp) {
            rng = rng * 1664525u + 1013904223u;
            v = 0.02f * (static_cast<float>((rng >> 8) & 0xFFFF) / 65536.0f - 0.5f);
        }
        n60_binaural_profile prof{};
        prof.structSize = sizeof prof;
        prof.taps = 300;
        prof.orientations = 3;
        prof.yawStartDeg = -90;
        prof.yawStepDeg = 90;
        prof.equalEarChannel = 3;
        prof.declaredLatency = 10;
        prof.responses = resp;
        const float peq[8] = {0, static_cast<float>(1000 * rate / 48000), 3, 1, 1, static_cast<float>(300 * rate / 48000), -2, 0.7f};
        n60_layout_options o{};
        o.structSize = sizeof o;
        o.sampleRate = rate;
        o.maxBlockFrames = N;
        o.graphChannels = 8;
        o.layout = &lay;
        o.midSide = 1;
        o.peq = peq;
        o.peqParamCount = 8;
        o.linkedDynamics = 1;
        o.protection = 1;
        n60_layout_graph *spk = nullptr, *bin = nullptr;
        CHECK(n60_layout_graph_build(&o, &spk) == N60_STATUS_OK, "speakers graph at %.0f", rate);
        o.mode = N60_MODE_BINAURAL;
        o.binaural = &prof;
        CHECK(n60_layout_graph_build(&o, &bin) == N60_STATUS_OK, "binaural graph at %.0f", rate);
        if (spk == nullptr || bin == nullptr) continue;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(n60_layout_graph_desc(spk), &g) == N60_STATUS_OK, "build S7 graph");
        if (g == nullptr) continue;
        static float buf[8][N], obuf[8][N];
        const float *in[8];
        float *out[8];
        for (int c = 0; c < 8; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        long blocks = 0;
        for (int round = 0; round < 6; round++) {
            CHECK(n60_graph_publish(g, n60_layout_graph_desc((round & 1) ? spk : bin)) == N60_STATUS_OK, "publish S7");
            for (int step = 0; step < 600; step++) {
                const n60_param_record rec[3] = {{N60_LSTAGE_BINAURAL, 0, -120.0f + static_cast<float>((step * 37) % 240), 0},
                                                 {N60_LSTAGE_BINAURAL, 1, static_cast<float>(step % 40), 0},
                                                 {N60_LSTAGE_BINAURAL, 2, 5.0f, 0}};
                if (round & 1) n60_graph_post_params(g, rec, 0); else n60_graph_post_params(g, rec, 3);
                for (int c = 0; c < 8; c++) {
                    for (uint32_t i = 0; i < N; i++) {
                        rng = rng * 1664525u + 1013904223u;
                        buf[c][i] = c < 6 ? 0.3f * (static_cast<float>((rng >> 8) & 0xFFFF) / 65536.0f - 0.5f) : 0.0f;
                    }
                }
                allocs = 0;
                frees = 0;
                armed = true;
                n60_status st = n60_graph_process(g, in, out, N);
                armed = false;
                ++blocks;
                CHECK(st == N60_STATUS_OK, "process S7");
                CHECK(allocs == 0 && frees == 0, "rate %.0f S7 round %d step %d: realtime call allocated %ld / freed %ld", rate,
                      round, step, allocs.load(), frees.load());
                n60_rebuild_status rs{};
                rs.structSize = sizeof rs;
                n60_graph_get_rebuild_status(g, &rs);
                if (step > 2 && rs.state == 0) break;
            }
            n60_graph_collect(g);
        }
        CHECK(blocks > 6, "S7 rounds ran");
        n60_graph_retire(g);
        n60_layout_graph_free(spk);
        n60_layout_graph_free(bin);
    }
    // S7b: eight sub lanes with per-sub EQ; live gain, polarity and EQ edits every block and a sub-count
    // rebuild (8 default-mode subs to 3 host-weighted and back) allocate nothing in the callback.
    for (double rate : rates) {
        constexpr uint32_t N = 256, CH = 11;
        float bass8[9 + 4 + 1 + 7 * 8], bass3[9 + 4 + 1 + 2 * 8];
        auto fill = [](float *p, uint32_t subs, bool weighted) {
            const float head[9] = {200, -6, 3, 2, 120, 0, 0, 0, 1};
            std::memcpy(p, head, sizeof head);
            uint32_t n = 9;
            p[n++] = 0; p[n++] = 50; p[n++] = 3; p[n++] = 1;
            p[n++] = static_cast<float>(subs - 1) + (weighted ? 8.0f : 0.0f);
            for (uint32_t q = 1; q < subs; ++q) {
                p[n++] = static_cast<float>(3 + q); p[n++] = -1.0f * static_cast<float>(q); p[n++] = static_cast<float>(q & 1u); p[n++] = 1;
                p[n++] = 0; p[n++] = 50; p[n++] = 3; p[n++] = 1;
            }
            return n;
        };
        const uint32_t n8 = fill(bass8, 8, false), n3 = fill(bass3, 3, true);
        n60_stage_desc a = stage(N60_STAGE_BASS_MGMT, 1, 0, bass8, n8), b = stage(N60_STAGE_BASS_MGMT, 1, 0, bass3, n3);
        a.laneMask = b.laneMask = 0x3;
        n60_graph_desc da{}, db{};
        da.structSize = db.structSize = sizeof da;
        da.abiVersion = db.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = CH;
        da.stages = &a; da.stageCount = 1;
        db.stages = &b; db.stageCount = 1;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build S7b graph at %.0f", rate);
        if (g == nullptr) continue;
        static float buf[CH][N], obuf[CH][N];
        const float *in[CH];
        float *out[CH];
        for (uint32_t c = 0; c < CH; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        uint32_t seed = 3;
        for (int round = 0; round < 6; round++) {
            n60_graph_desc &d = (round % 2 == 0) ? db : da;
            CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish S7b");
            for (int step = 0; step < 300; step++) {
                const n60_param_record rec[3] = {{1, 6, static_cast<float>(step % 7) - 3.0f, 0},
                                                 {1, 7, static_cast<float>(step & 1), 0},
                                                 {1, 11, static_cast<float>((step * 5) % 24) - 12.0f, 0}};
                n60_graph_post_params(g, rec, 3);
                for (uint32_t c = 0; c < CH; c++) {
                    for (uint32_t i = 0; i < N; i++) {
                        seed = seed * 1664525u + 1013904223u;
                        buf[c][i] = 0.3f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                    }
                }
                allocs = 0;
                frees = 0;
                armed = true;
                n60_status st = n60_graph_process(g, in, out, N);
                armed = false;
                CHECK(st == N60_STATUS_OK, "process S7b");
                CHECK(allocs == 0 && frees == 0, "rate %.0f S7b round %d step %d: realtime call allocated %ld / freed %ld", rate,
                      round, step, allocs.load(), frees.load());
                n60_rebuild_status rs{};
                rs.structSize = sizeof rs;
                n60_graph_get_rebuild_status(g, &rs);
                if (step > 2 && rs.state == 0) break;
            }
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // E6 S8c: meters (with over-range counting), compressor, expander and protection while the
    // control thread reads the ABI v8 readbacks between blocks; the audio call must not allocate.
    for (double rate : rates) {
        constexpr uint32_t CH = 2, N = 256;
        const float comp[10] = {-20, 4, 6, 1, 50, 0, 0, 1, 80, 1};
        const float expa[6] = {-50, 2, -40, 2, 50, 1};
        const float prot[18] = {1, -3, 1, 50, 5, 1, 4, 1, 6, 0, 0.5f, 2, 0, 1, 0, 2, 6, 1};
        const float xo[8] = {120, 1, 0, 1, 0, 1, 80, 0.7f};
        n60_stage_desc st[7] = {stage(N60_STAGE_METER_IN, 1, N60_LANE_ALL, nullptr, 0),
                                stage(N60_STAGE_COMPRESSOR, 2, 0, comp, 10),
                                stage(N60_STAGE_EXPANDER, 3, 0, expa, 6),
                                stage(N60_STAGE_METER_OUT, 4, N60_LANE_ALL, nullptr, 0),
                                stage(N60_STAGE_STEREO_CROSSOVER, 7, 0, xo, 8, 0, 1),
                                stage(N60_STAGE_PROTECTION, 5, N60_LANE_ALL, prot, 18),
                                stage(N60_STAGE_FINAL_METER, 6, N60_LANE_ALL, nullptr, 0)};
        st[1].laneMask = st[2].laneMask = 0x3;
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = CH;
        d.stages = st;
        d.stageCount = 7;
        n60_graph *g = nullptr;
        { n60_status bs = n60_graph_build(&d, &g); CHECK(bs == N60_STATUS_OK, "build S8c graph at %.0f (status %d)", rate, static_cast<int>(bs)); }
        if (g == nullptr) continue;
        static float buf[CH][N], obuf[CH][N];
        const float *in[CH];
        float *out[CH];
        for (uint32_t c = 0; c < CH; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        float peakGr = 0.0f;
        uint64_t overTotal = 0;
        uint32_t seed = 11;
        for (int step = 0; step < 400; step++) {
            for (uint32_t c = 0; c < CH; c++) {
                for (uint32_t i = 0; i < N; i++) {
                    seed = seed * 1664525u + 1013904223u;
                    buf[c][i] = 3.0f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);  // over-range input
                }
            }
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s = n60_graph_process(g, in, out, N);
            armed = false;
            CHECK(s == N60_STATUS_OK, "process S8c");
            CHECK(allocs == 0 && frees == 0, "rate %.0f S8c step %d: realtime call allocated %ld / freed %ld", rate, step,
                  allocs.load(), frees.load());
            n60_dynamics_readback r{};
            r.structSize = sizeof r;
            for (uint32_t stageId : {2u, 3u, 5u}) {
                for (uint32_t lane = 0; lane < CH; lane++) {
                    CHECK(n60_graph_read_dynamics(g, stageId, lane, &r) == N60_STATUS_OK, "read dynamics %u", stageId);
                    if (stageId == 5u && r.grMaxDb > peakGr) peakGr = r.grMaxDb;
                }
            }
            for (uint32_t stageId : {1u, 4u, 6u}) {
                for (uint32_t lane = 0; lane < CH; lane++) {
                    uint64_t over = 0;
                    CHECK(n60_graph_read_over_range(g, stageId, lane, &over) == N60_STATUS_OK, "read over-range %u", stageId);
                    if (stageId == 1u) overTotal += over;
                }
            }
        }
        CHECK(peakGr > 0.0f, "rate %.0f S8c: limiter reduction was never read back", rate);
        CHECK(overTotal > 0, "rate %.0f S8c: input over-range was never counted", rate);
        n60_graph_retire(g);
    }
    // ABI v13 EXTERNAL stage: a host callback runs in the graph, through publishes (with the default
    // warm-up and crossfade, where the follower reuses the cached delta), live bypass and a failing host.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const float active = 1.0f, gain = 0.9f, gain2 = 1.1f;
        struct Host { int calls = 0; bool fail = false; };
        Host host;
        auto fn = [](void *c, const float *const *in, float *const *out, uint32_t ch, uint32_t frames) -> int {
            Host *h = static_cast<Host *>(c);
            h->calls++;
            if (h->fail) return 0;
            for (uint32_t k = 0; k < ch; k++)
                for (uint32_t i = 0; i < frames; i++) out[k][i] = 0.5f * in[k][i];
            return 1;
        };
        n60_stage_desc ext = stage(N60_STAGE_EXTERNAL, 2, 0, &active, 1, 32);
        ext.laneMask = 3;
        n60_stage_desc a[2] = {stage(N60_STAGE_GAIN, 1, N60_LANE_ALL, &gain, 1), ext};
        n60_stage_desc b[2] = {stage(N60_STAGE_GAIN, 1, N60_LANE_ALL, &gain2, 1), ext};
        n60_graph_desc da{}, db{};
        da.structSize = db.structSize = sizeof da;
        da.abiVersion = db.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = 2;
        da.stages = a;
        db.stages = b;
        da.stageCount = db.stageCount = 2;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build external");
        CHECK(n60_graph_set_external_processor(g, fn, &host, 2) == N60_STATUS_OK, "register external");
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.1f * std::sin(0.05f * i); r[i] = 0.1f * std::cos(0.07f * i); }
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};
        for (int round = 0; round < 12; round++) {
            CHECK(n60_graph_publish(g, (round & 1) ? &db : &da) == N60_STATUS_OK, "publish external");
            host.fail = (round % 5) == 4;
            for (int blk = 0; blk < 12; blk++) {
                n60_param_record rec{2, 0, (blk % 7) == 3 ? 0.0f : 1.0f, 0};
                CHECK(n60_graph_post_params(g, &rec, 1) == N60_STATUS_OK, "post external");
                allocs = 0;
                frees = 0;
                armed = true;
                n60_status st = n60_graph_process(g, in, out, N);
                st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 77));
                armed = false;
                CHECK(st == N60_STATUS_OK, "process external");
                CHECK(allocs == 0 && frees == 0, "rate %.0f external round %d: realtime call allocated %ld / freed %ld",
                      rate, round, allocs.load(), frees.load());
            }
            n60_graph_collect(g);
        }
        CHECK(host.calls > 0, "external host was called");
        n60_graph_set_external_processor(g, nullptr, nullptr, 0);
        n60_graph_retire(g);
    }
    // E6 S9a2: a 7.1.4 (12 lane) graph with the program stages on every lane set the unified graph maps
    // (denoiser, M/S around a PEQ, dynamic EQ, program FIR, linked compressor and expander, bass management
    // to two lanes, room and speaker IR on the front pair, ambient, core dynamics, front pair stages, output
    // gain, pause gate, delay, protection and the final meter), published, edited live and rendered.
    for (double rate : rates) {
        constexpr uint32_t CH = 12, N = 512;
        const float gain = 0.8f, gain2 = 1.1f, delay = 24;
        const float dn[9] = {1, 0, 0.8f, -50, 1, 100, 4000, 0, 0};
        const float peq[8] = {0, static_cast<float>(1000 * rate / 48000), 4, 1, 1, static_cast<float>(250 * rate / 48000), -2, 0.7f};
        float band[16] = {1, 0, 1000, 1, 0, -30, 4, -24, 10, 10, 0, -60, 1, 0, 1, 20};
        band[2] = static_cast<float>(1000 * rate / 48000);
        const float comp[10] = {-20, 4, 6, 1, 100, 0, 0, 1, 80, 1};
        const float exp6[6] = {-50, 2, -30, 1, 100, 0};
        const float bm[9] = {80, 0, 10, 11, 120, 0, 0, 0, 0};
        // E4 S30c (G9): the same stage with the live section trailer (n = 17), so the audio callback's zero-allocation
        // check covers the 20-section path and its crossfades.
        float ambT[62] = {3, 100, 0, 1, 1000, 1, 1, 8000, 0, 1, 17};
        for (int k = 0; k < 17; k++) {
            ambT[11 + 3 * k] = 200.0f * std::pow(2.0f, static_cast<float>(k) / 3.0f);
            ambT[12 + 3 * k] = -1.0f - 0.2f * static_cast<float>(k % 4);
            ambT[13 + 3 * k] = 4.32f;
        }
        const float cf2[1] = {0.35f}, cf[1] = {0.2f}, ct[36] = {8, 2, 0.3f, 6, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0}, og[1] = {0.9f};
        const float gate[5] = {-90, 6, 10, 5, 5};
        const float prot[7] = {1, -1, 1, 50, 5, 1, 2};
        float taps[700], room[300];
        for (int i = 0; i < 700; i++) taps[i] = 0.001f * static_cast<float>(std::sin(0.1 * i));
        for (int i = 0; i < 300; i++) room[i] = 0.002f * static_cast<float>(std::sin(0.2 * i));
        constexpr uint32_t ALL = (1u << CH) - 1, MAINS = 0x3FF, FRONT = 0x3;
        n60_stage_desc a[24] = {
            stage(N60_STAGE_SANITISE, 1, N60_LANE_ALL, nullptr, 0),
            stage(N60_STAGE_METER_IN, 2, N60_LANE_ALL, nullptr, 0),
            stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, &gain, 1),
            stage(N60_STAGE_DENOISER, 4, 0, dn, 9),
            stage(N60_STAGE_MS_ENCODE, 5, 0, nullptr, 0, 0, 1),
            stage(N60_STAGE_PEQ, 6, N60_LANE_ALL, peq, 8),
            stage(N60_STAGE_DYN_EQ, 7, 0, band, 16),
            stage(N60_STAGE_MS_DECODE, 8, 0, nullptr, 0, 0, 1),
            stage(N60_STAGE_FIR, 9, 0, taps, 700, 5),
            stage(N60_STAGE_COMPRESSOR, 10, 0, comp, 10),
            stage(N60_STAGE_EXPANDER, 11, 0, exp6, 6),
            stage(N60_STAGE_METER_OUT, 12, N60_LANE_ALL, nullptr, 0),
            stage(N60_STAGE_BASS_MGMT, 13, 0, bm, 9),
            stage(N60_STAGE_ROOM_FIR, 14, 0, room, 300),
            stage(N60_STAGE_SPEAKER_IR, 15, 0, room, 150),
            stage(N60_STAGE_AMBIENT, 16, 0, ambT, 62),
            stage(N60_STAGE_CROSSFEED, 17, 0, cf2, 1, 0, 1),  // ABI v55: was SYMMETRY (retired)
            stage(N60_STAGE_CROSSFEED, 18, 0, cf, 1, 0, 1),
            stage(N60_STAGE_CROSSTALK, 19, 0, ct, 36, 0, 1),
            stage(N60_STAGE_OUTPUT_GAIN, 20, N60_LANE_ALL, og, 1),
            stage(N60_STAGE_PAUSE_GATE, 21, 0, gate, 5),
            stage(N60_STAGE_DELAY, 22, N60_LANE_ALL, &delay, 1, 256),
            stage(N60_STAGE_PROTECTION, 23, N60_LANE_ALL, prot, 7),
            stage(N60_STAGE_FINAL_METER, 24, N60_LANE_ALL, nullptr, 0),
        };
        for (int i : {3, 6, 8, 9, 10, 15, 20}) a[i].laneMask = ALL;
        a[8].laneMask = MAINS; a[9].laneMask = MAINS; a[10].laneMask = MAINS;
        a[12].laneMask = MAINS;
        a[13].laneMask = FRONT; a[14].laneMask = FRONT;
        n60_stage_desc b[3] = {a[0], stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, &gain2, 1), a[22]};
        n60_graph_desc da{}, db{};
        da.structSize = db.structSize = sizeof da;
        da.abiVersion = db.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = CH;
        da.stages = a; da.stageCount = 24;
        db.stages = b; db.stageCount = 3;
        n60_graph *g = nullptr;
        { n60_status bs = n60_graph_build(&da, &g); CHECK(bs == N60_STATUS_OK, "build 7.1.4 graph at %.0f (status %d)", rate, static_cast<int>(bs)); }
        if (g == nullptr) continue;
        { n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0}; n60_graph_set_rebuild_options(g, &instant); }
        static float buf[CH][N], obuf[CH][N];
        const float *in[CH];
        float *out[CH];
        for (uint32_t c = 0; c < CH; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        uint32_t seed = 21;
        for (int round = 0; round < 16; round++) {
            n60_graph_desc &d = (round % 8 == 7) ? db : da;
            CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish 7.1.4");
            n60_param_record rec[3] = {{3, 0, 0.7f + 0.01f * round, 0}, {10, 0, -30.0f + round, 0}, {20, 0, 0.8f, 0}};
            n60_status ps = n60_graph_post_params(g, rec, (round % 8 == 7) ? 1 : 3);
            CHECK(ps == N60_STATUS_OK, "post 7.1.4 (%d)", ps);
            for (uint32_t c = 0; c < CH; c++) {
                for (uint32_t i = 0; i < N; i++) {
                    seed = seed * 1664525u + 1013904223u;
                    buf[c][i] = 0.3f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                }
            }
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status st = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 4; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 1 + 100 * k));
            armed = false;
            CHECK(st == N60_STATUS_OK, "process 7.1.4");
            CHECK(allocs == 0 && frees == 0, "rate %.0f 7.1.4 round %d: realtime call allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // E8 S7: DRIVER_FIR (single band) and DRIVER_FIR_TWO_BAND on two lanes render without allocating, across publishes.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        static float taps[1500];
        static float two[4 + 300 + 200];
        for (int i = 0; i < 1500; i++) taps[i] = 0.0005f * static_cast<float>(std::sin(0.07 * i));
        const uint32_t D = rate > 200000 ? 16 : (rate > 100000 ? 8 : 4);
        two[0] = static_cast<float>(D); two[1] = 300; two[2] = 200; two[3] = 64;
        for (int i = 4; i < 504; i++) two[i] = 0.001f * static_cast<float>(std::cos(0.05 * i));
        n60_stage_desc a[2] = {stage(N60_STAGE_DRIVER_FIR, 1, 0, taps, 1500, 700), stage(N60_STAGE_DRIVER_FIR_TWO_BAND, 2, 1, two, 504, 900)};
        n60_stage_desc b[1] = {a[0]};
        n60_graph_desc da{}, db{};
        da.structSize = db.structSize = sizeof da;
        da.abiVersion = db.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = db.sampleRate = rate;
        da.maxBlockFrames = db.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = db.inputChannels = db.outputChannels = 2;
        da.stages = a; da.stageCount = 2;
        db.stages = b; db.stageCount = 1;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build driver FIR at %.0f", rate);
        if (g == nullptr) continue;
        n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0};
        n60_graph_set_rebuild_options(g, &instant);
        float l[N], r[N], ol[N], orr[N];
        for (uint32_t i = 0; i < N; i++) { l[i] = 0.1f * std::sin(0.05f * i); r[i] = 0.1f * std::cos(0.07f * i); }
        const float *in[2] = {l, r};
        float *out[2] = {ol, orr};
        for (int round = 0; round < 12; round++) {
            CHECK(n60_graph_publish(g, (round & 1) ? &db : &da) == N60_STATUS_OK, "publish driver FIR");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status st = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 4; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 1 + 100 * k));
            armed = false;
            CHECK(st == N60_STATUS_OK, "process driver FIR");
            CHECK(allocs == 0 && frees == 0, "rate %.0f driver FIR round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // E9 S1: the non-uniform FIR (firScheme 1) at 262,144 taps on eight lanes: build and swap off the callback,
    // then process allocation-free across tick boundaries and block sizes.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        static float longTaps[262144];
        for (int i = 0; i < 262144; i++) longTaps[i] = 0.0001f * static_cast<float>(std::sin(0.013 * i));
        n60_stage_desc a[1] = {stage(N60_STAGE_FIR, 1, N60_LANE_ALL, longTaps, 262144)};
        n60_graph_desc da{};
        da.structSize = sizeof da;
        da.abiVersion = N60_GRAPH_ABI_VERSION;
        da.sampleRate = rate;
        da.maxBlockFrames = N;
        da.inputChannels = da.outputChannels = 8;
        da.stages = a;
        da.stageCount = 1;
        da.firScheme = N60_FIR_SCHEME_NONUNIFORM;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&da, &g) == N60_STATUS_OK, "build long FIR at %.0f", rate);
        if (g == nullptr) continue;
        static float buf[8][N], obuf[8][N];
        const float *in[8];
        float *out[8];
        for (int c = 0; c < 8; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        uint32_t seed = 11;
        for (int round = 0; round < 6; round++) {
            for (int c = 0; c < 8; c++)
                for (uint32_t i = 0; i < N; i++) {
                    seed = seed * 1664525u + 1013904223u;
                    buf[c][i] = 0.2f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                }
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status st = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 4; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, 1 + 100 * k));
            armed = false;
            CHECK(st == N60_STATUS_OK, "process long FIR");
            CHECK(allocs == 0 && frees == 0, "rate %.0f long FIR round %d: allocated %ld / freed %ld", rate, round, allocs.load(),
                  frees.load());
        }
        n60_graph_retire(g);
    }

    // E6 S12e: a wide PEQ chain (three stages) with a constant-Q section and a Linkwitz pair, edited live between blocks:
    // the realtime call allocates and frees nothing.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        float p0[64], p1[64], p2[16];
        for (int k = 0; k < 16; k++) {
            const float row[4] = {static_cast<float>(k % 2 == 0 ? 0 : 8), 200.0f + 100.0f * k, 1.5f, 1.0f};
            // E33 S26: the second stage runs matched types (16 to 24), whose design also runs on the live-edit path.
            const float matched[4] = {static_cast<float>(k % 4 == 0 ? 16 : k % 4 == 1 ? 17 : k % 4 == 2 ? 18 : 24), 200.0f + 100.0f * k, 1.5f, 1.0f};
            std::memcpy(p0 + 4 * k, row, sizeof row);
            std::memcpy(p1 + 4 * k, matched, sizeof matched);
        }
        const float lt[8] = {9, 1.0f, -1.9f, 0.9f, 10, -1.8f, 0.81f, 0};
        std::memcpy(p2, lt, sizeof lt);
        const float tail[8] = {8, 3000, 3, 1.2f, 0, 5000, -2, 1.0f};
        std::memcpy(p2 + 8, tail, sizeof tail);
        n60_stage_desc st[3] = {stage(N60_STAGE_PEQ, 1, 0, p0, 64), stage(N60_STAGE_PEQ, 2, 0, p1, 64), stage(N60_STAGE_PEQ, 3, 0, p2, 16)};
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 1;
        d.stages = st;
        d.stageCount = 3;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build wide peq");
        float l[N], ol[N];
        for (uint32_t i = 0; i < N; i++) l[i] = 0.3f * std::sin(0.9f * i);
        const float *in[1] = {l};
        float *out[1] = {ol};
        for (int round = 0; round < 20; round++) {
            n60_param_record rec[4] = {{1, 2, static_cast<float>(round % 5), 0}, {2, 6, 0.5f + 0.1f * round, 0},
                                       {3, 10, -0.5f - 0.05f * round, 0}, {2, 8, static_cast<float>(round % 2 == 0 ? 19 : 16), 0}};
            CHECK(n60_graph_post_params(g, rec, 4) == N60_STATUS_OK, "post wide peq");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, in, out, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, in, out, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process wide peq");
            CHECK(allocs == 0 && frees == 0, "wide peq rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }
    // E6 S12g4: a 9.1.6 (16 lane) graph with the whole program family on every lane or pair: cleanup on eight pairs and on one
    // lane (ABI v29), a PEQ, an optimizer-style FIR on a lane, image and de-ess on the front pair, and a delay. Live edits
    // redesign the cleanup filters between blocks; the realtime call allocates and frees nothing at the eight rates.
    for (double rate : rates) {
        constexpr uint32_t N = 512, C = 16;
        float clean[26] = {1, 1, 20, 1, 1, 50, 3, 20, 1, 50};
        for (int i = 10; i < 26; ++i) clean[i] = -30;
        const float img[8] = {1, 1, 0, 200, 4000, 0.5f, 1.5f, 1.5f};
        const float dee[12] = {1, 3500, -3, 1, 6500, -30, 6, -12, 2, 1, 50, 0};
        const float peq[8] = {0, static_cast<float>(1000 * rate / 48000), 3, 1, 1, static_cast<float>(200 * rate / 48000), -2, 0.7f};
        const float delay = 64;
        float taps[301] = {};
        taps[150] = 1.0f;
        std::vector<n60_stage_desc> st;
        for (uint32_t pair = 0; pair < C / 2; ++pair) st.push_back(stage(N60_STAGE_CLEANUP, 10 + pair, 2 * pair, clean, 26, 0, 2 * pair + 1));
        st.push_back(stage(N60_STAGE_CLEANUP, 30, 3, clean, 26, 0, 3));
        st.push_back(stage(N60_STAGE_PEQ, 40, N60_LANE_ALL, peq, 8));
        st.push_back(stage(N60_STAGE_FIR, 41, 2, taps, 301, 150));
        st.push_back(stage(N60_STAGE_IMAGE, 42, 0, img, 8, 0, 1));
        st.push_back(stage(N60_STAGE_DEESS, 43, 0, dee, 12, 0, 1));
        st.push_back(stage(N60_STAGE_DELAY, 44, N60_LANE_ALL, &delay, 1, 128));
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = C;
        d.stages = st.data();
        d.stageCount = static_cast<uint32_t>(st.size());
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build 9.1.6");
        std::vector<std::vector<float>> in(C, std::vector<float>(N)), out(C, std::vector<float>(N));
        const float *ip[C];
        float *op[C];
        for (uint32_t c = 0; c < C; ++c) {
            for (uint32_t i = 0; i < N; ++i) in[c][i] = 0.1f * std::sin(0.03f * static_cast<float>(i) * static_cast<float>(c + 1)) + 0.05f;
            ip[c] = in[c].data();
            op[c] = out[c].data();
        }
        for (int round = 0; round < 20; ++round) {
            n60_param_record rec[3] = {{10, 2, 12.0f + static_cast<float>(round % 10), 0}, {30, 0, static_cast<float>(round & 1), 0},
                                       {13, 5, 50.0f + 0.5f * static_cast<float>(round % 8), 0}};
            CHECK(n60_graph_post_params(g, rec, 3) == N60_STATUS_OK, "post 9.1.6");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s2 = n60_graph_process(g, ip, op, N);
            for (int k = 0; k < 3; k++) s2 = static_cast<n60_status>(s2 | n60_graph_process(g, ip, op, 1 + 97 * k));
            armed = false;
            CHECK(s2 == N60_STATUS_OK, "process 9.1.6");
            CHECK(allocs == 0 && frees == 0, "9.1.6 rate %.0f round %d: allocated %ld / freed %ld", rate, round, allocs.load(), frees.load());
        }
        n60_graph_retire(g);
    }
    // E14 S1: the upmix engine allocates only in init; process, setStrength and reset allocate nothing.
    for (double rate : rates) {
        n60_layout layout;
        std::memset(&layout, 0, sizeof layout);
        n60_layout_standard(N60_LAYOUT_7_1_4, &layout);
        n60_upmix_config cfg;
        std::memset(&cfg, 0, sizeof cfg);
        cfg.structSize = sizeof cfg;
        cfg.channelCount = layout.channelCount;
        for (uint32_t c = 0; c < layout.channelCount; ++c) cfg.roles[c] = layout.roles[c];
        cfg.sampleRate = rate;
        cfg.strength = 0.5f;
        cfg.seed = 1;
        n60::upmix::Engine engine;
        std::vector<float> arena(n60::upmix::Engine::arenaFloats(cfg) + 4);
        float *aligned = arena.data() + ((16 - reinterpret_cast<uintptr_t>(arena.data()) % 16) % 16) / sizeof(float);
        CHECK(engine.init(cfg, aligned, arena.size() - 4), "upmix init at %.0f", rate);
        const uint32_t blk = 777;
        std::vector<float> l(blk), r(blk);
        std::vector<std::vector<float>> lanes(cfg.channelCount, std::vector<float>(blk));
        float *ptrs[N60_LAYOUT_MAX_CHANNELS];
        for (uint32_t c = 0; c < cfg.channelCount; ++c) ptrs[c] = lanes[c].data();
        for (uint32_t i = 0; i < blk; ++i) { l[i] = 0.1f * std::sin(0.02f * static_cast<float>(i)); r[i] = 0.05f * std::cos(0.03f * static_cast<float>(i)); }
        allocs = 0;
        frees = 0;
        armed = true;
        for (int round = 0; round < 40; ++round) {
            engine.setStrength(static_cast<float>(round % 5) * 0.25f);
            if (round == 20) engine.reset();
            engine.process(l.data(), r.data(), ptrs, blk);
        }
        armed = false;
        CHECK(allocs == 0 && frees == 0, "upmix rate %.0f: allocated %ld / freed %ld", rate, allocs.load(), frees.load());
    }
    // E21 S12 part 8: the per-frame headphone, binaural, loudness-capture and driver-processing calls allocate and free nothing.
    for (double rate : {44100.0, 48000.0, 96000.0, 192000.0, 384000.0}) {
        N60HeadphoneDSPSnapshot hp = N60HeadphoneDSPSnapshotMakeUnity(rate);
        N60HeadphoneDSPSetChannelEQBand(&hp, 0, 0, N60BiquadFilterTypePeaking, 1000.0, 4.0, 1.0, true);
        N60HeadphoneDSPSetChannelDelayFrames(&hp, 1, 30);
        N60HeadphoneDSPSetCrossfeed(&hp, 0.6f, 30.0, 0.0875, 700.0, true);
        N60HeadphoneDSPRuntime *hr = N60HeadphoneDSPRuntimeCreate();
        CHECK(hr && N60HeadphoneDSPRuntimePrepare(hr, &hp), "headphone prepare");

        N60ProgramChannelLayout lay = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutFiveOne);
        N60BinauralProfileDescriptor d = N60BinauralProfileDescriptorMake(rate, lay, N60BinauralProfileKindHRTF, 256u);
        std::vector<float> L(6u * 256u, 0.0f), R(6u * 256u, 0.0f);
        for (uint32_t c = 0; c < 6u; ++c) { L[c * 256u + 3u] = 0.5f; R[c * 256u + 7u] = 0.5f; }
        N60HeadTrackedBinauralRuntime *bt = N60HeadTrackedBinauralRuntimeCreate(d, L.data(), R.data());
        CHECK(bt != nullptr, "binaural create");
        N60LoudnessCapture *lc = N60LoudnessCaptureCreate(2u, 8u, rate);
        CHECK(lc != nullptr, "loudness create");
        if (lc) N60LoudnessCaptureSetDemand(lc, true);
        N60SpeakerDriverProcessingSnapshot ds = N60SpeakerDriverProcessingSnapshotMakeBypassed();
        const N60BiquadCoefficients eq = {0.9f, -0.5f, 0.2f, -0.4f, 0.1f};
        for (uint32_t b = 0; b < 3u; ++b)
            N60SpeakerDriverProcessingSnapshotSetBus(&ds, b, true, &eq, 1u, 0.8f, false, 7u * b, 0.3f, true, 0.5f, 0.999f);
        ds.valid = true;
        ds.enabled = true;
        auto *dr = new N60SpeakerDriverProcessingRuntime();
        CHECK(N60SpeakerDriverProcessingRuntimeConfigure(dr, ds), "driver configure");
        if (!hr || !bt || !lc) continue;
        N60HeadPose pose{};
        pose.yawDegrees = 15.0;
        std::vector<float> L2 = L;
        allocs = 0;
        frees = 0;
        armed = true;
        // The generation change itself is control-thread work and may allocate, so it runs unarmed below.
        for (int i = 0; i < 4000; ++i) {
            float l = 0, r = 0, in6[6], in2[2] = {0.1f, -0.1f}, out8[8] = {};
            for (int c = 0; c < 6; ++c) in6[c] = 0.01f * (float)((i + c) % 17);
            N60HeadphoneDSPProcessStereoFrame(hr, &hp, in6[0], in6[1], &l, &r);
            if (i % 64 == 0) N60HeadTrackedBinauralRuntimeBeginBuffer(bt);
            N60HeadTrackedBinauralRuntimeProcessFrame(bt, in6, 6u, &l, &r);
            if (i % 500 == 0) {
                N60LoudnessCaptureBlock b = N60LoudnessCaptureBeginBlock(lc, 500u);
                for (uint32_t f = 0; f < b.frames; ++f) {
                    N60LoudnessCaptureWriteInput(lc, b, f, in2);
                    N60LoudnessCaptureWriteOutput(lc, b, f, out8);
                }
                N60LoudnessCaptureCommit(lc, b);
            }
            float v[N60_SPEAKER_DRIVER_BUS_COUNT] = {0.3f, -0.9f, 0.2f};
            N60SpeakerDriverProcessingRuntimeProcessValues(dr, v);
        }
        armed = false;
        CHECK(allocs == 0 && frees == 0, "part 8 per-frame rate %.0f: allocated %ld / freed %ld", rate, allocs.load(), frees.load());
        // A head-pose generation change prepared off the callback, then crossfaded on it: the callback side stays clean.
        CHECK(N60HeadTrackedBinauralRuntimePrepareGeneration(bt, d, L2.data(), R.data(), pose, 128u, 256u), "prepare generation");
        allocs = 0;
        frees = 0;
        armed = true;
        for (int i = 0; i < 2000; ++i) {
            float l = 0, r = 0, in6[6] = {0.1f, 0.2f, 0.0f, 0.0f, 0.1f, -0.1f};
            if (i % 64 == 0) N60HeadTrackedBinauralRuntimeBeginBuffer(bt);
            N60HeadTrackedBinauralRuntimeProcessFrame(bt, in6, 6u, &l, &r);
        }
        armed = false;
        CHECK(allocs == 0 && frees == 0, "part 8 crossfade rate %.0f: allocated %ld / freed %ld", rate, allocs.load(), frees.load());
        delete dr;
        N60LoudnessCaptureDestroy(lc);
        N60HeadTrackedBinauralRuntimeDestroy(bt);
        N60HeadphoneDSPRuntimeDestroy(hr);
    }
    // E38 S2 (G5): the band-limited table generators (types 6 and 7) render without allocating, and the moving-mic
    // averager's push, snapshot and finish (called per block from the monitor's drain) allocate nothing either.
    for (double rate : rates) {
        constexpr uint32_t N = 512;
        const uint32_t period = n60_measure_movavg_period(rate);
        for (uint32_t type : {N60_GENERATOR_PERIODIC_BAND_PINK, N60_GENERATOR_BAND_WHITE}) {
            const float high = static_cast<float>(std::fmin(20000.0, 0.45 * rate));
            const float gp[11] = {static_cast<float>(type), -20, -6, 1000, 20, high, static_cast<float>(period), 1, 1, 1, 60};
            n60_stage_desc s = stage(N60_STAGE_GENERATOR, 1, N60_LANE_ALL, gp, 11);
            n60_graph_desc d{};
            d.structSize = sizeof d;
            d.abiVersion = N60_GRAPH_ABI_VERSION;
            d.sampleRate = rate;
            d.maxBlockFrames = N;
            d.inputChannels = d.outputChannels = 2;
            d.stages = &s;
            d.stageCount = 1;
            n60_graph *g = nullptr;
            CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "generator type %u build at %.0f", type, rate);
            if (g == nullptr) continue;
            float l[N] = {}, r[N] = {}, ol[N], orr[N];
            const float *in[2] = {l, r};
            float *out[2] = {ol, orr};
            n60_graph_process(g, in, out, N);  // first block adopts the snapshot
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status st = N60_STATUS_OK;
            for (int k = 0; k < 64; k++) st = static_cast<n60_status>(st | n60_graph_process(g, in, out, k % 3 ? N : 37));
            armed = false;
            CHECK(st == N60_STATUS_OK, "generator type %u process at %.0f", type, rate);
            CHECK(allocs == 0 && frees == 0, "generator type %u rate %.0f: allocated %ld / freed %ld", type, rate,
                  allocs.load(), frees.load());
            float peak = 0;
            for (uint32_t i = 0; i < N; i++) peak = std::fmax(peak, std::fabs(ol[i]));
            CHECK(peak > 0.0f, "generator type %u plays at %.0f", type, rate);
            n60_graph_retire(g);
        }

        n60_measure_movavg_params p;
        n60_measure_movavg_defaults(rate, &p);
        n60_measure_movavg *avg = nullptr;
        CHECK(n60_measure_movavg_create(&p, &avg) == 0, "movavg create at %.0f", rate);
        if (avg == nullptr) continue;
        std::vector<float> excitation(period), block(period);
        CHECK(n60_measure_movavg_excitation(&p, 1, excitation.data(), period) == 0, "movavg excitation at %.0f", rate);
        std::vector<double> hz(p.grid_points), db(p.grid_points), snr(p.grid_points);
        n60_measure_movavg_status status{};
        uint32_t lcg = 1;
        allocs = 0;
        frees = 0;
        armed = true;
        for (int frame = 0; frame < 2; frame++) {
            for (uint32_t i = 0; i < period; i++) { lcg = lcg * 1664525u + 1013904223u; block[i] = 1e-4f * ((lcg >> 9) / 8388608.0f - 0.5f); }
            n60_measure_movavg_push(avg, block.data(), period, N60_MEASURE_MOVAVG_NOISE, 0);
        }
        for (int frame = 0; frame < 10; frame++) {
            for (uint32_t off = 0; off < period; off += N)
                n60_measure_movavg_push(avg, excitation.data() + off, std::min<uint64_t>(N, period - off), N60_MEASURE_MOVAVG_SIGNAL,
                                        frame == 4 ? N60_MEASURE_MOVAVG_DROPOUT : 0);
            n60_measure_movavg_snapshot(avg, hz.data(), db.data(), p.grid_points, &status);
        }
        const int32_t finished = n60_measure_movavg_finish(avg, hz.data(), db.data(), snr.data(), p.grid_points, &status);
        armed = false;
        CHECK(finished == 0, "movavg finish at %.0f (%d)", rate, finished);
        CHECK(status.accepted_frames == 9 && status.rejected_dropout == 1, "movavg frames at %.0f: %u accepted, %u dropout",
              rate, status.accepted_frames, status.rejected_dropout);
        CHECK(allocs == 0 && frees == 0, "movavg rate %.0f: allocated %ld / freed %ld", rate, allocs.load(), frees.load());
        n60_measure_movavg_destroy(avg);
    }
    // E38 S8: BASS_MGMT phase modes (graph ABI 61). Linear and compensated trailers (FIR lanes, the LFE and unfiltered-lane
    // rings) render, publish between modes and reset without allocating at every rate.
    for (double rate : {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0}) {
        constexpr uint32_t N = 512, C = 5;
        const uint32_t L = static_cast<uint32_t>(rate / 40.0);  // 25 ms
        const uint32_t taps = 2 * L + 1;
        std::vector<std::vector<float>> trailers;
        for (uint32_t mode : {N60_BASS_PHASE_NONE, N60_BASS_PHASE_LINEAR, N60_BASS_PHASE_COMPENSATED}) {
            std::vector<float> p = {80, 0, 2, 3, 120, 0, 0, 0, 0, 0, 1, 4, 1, 4};
            if (mode != N60_BASS_PHASE_NONE) {
                p.insert(p.end(), {static_cast<float>(mode), static_cast<float>(L), static_cast<float>(taps), static_cast<float>(taps)});
                for (int band = 0; band < 2; band++) {
                    for (uint32_t i = 0; i < taps; i++) {
                        const double x = static_cast<double>(i) - L;
                        p.push_back(i == L ? 0.5f : static_cast<float>((band ? 1e-3 : -1e-3) * std::sin(0.01 * x) / (1.0 + std::fabs(x))));
                    }
                }
            }
            trailers.push_back(std::move(p));
        }
        std::vector<n60_stage_desc> st;
        std::vector<n60_graph_desc> ds;
        for (const auto &p : trailers) st.push_back(stage(N60_STAGE_BASS_MGMT, 1, 0, p.data(), static_cast<uint32_t>(p.size())));
        for (auto &s0 : st) s0.laneMask = 0x3;
        for (size_t k = 0; k < st.size(); k++) {
            n60_graph_desc d{};
            d.structSize = sizeof d;
            d.abiVersion = N60_GRAPH_ABI_VERSION;
            d.sampleRate = rate;
            d.maxBlockFrames = N;
            d.inputChannels = d.outputChannels = C;
            d.stages = &st[k];
            d.stageCount = 1;
            ds.push_back(d);
        }
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&ds[1], &g) == N60_STATUS_OK, "build phase-mode bass at %.0f", rate);
        if (g == nullptr) continue;
        { n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0}; n60_graph_set_rebuild_options(g, &instant); }
        CHECK(n60_graph_latency_frames(g) == 256 + L, "phase-mode latency at %.0f: %u", rate, n60_graph_latency_frames(g));
        static float buf[C][N], obuf[C][N];
        const float *in[C];
        float *out[C];
        for (uint32_t c = 0; c < C; c++) { in[c] = buf[c]; out[c] = obuf[c]; }
        uint32_t seed = 29;
        for (int round = 0; round < 12; round++) {
            if (round % 4 == 3) {
                CHECK(n60_graph_publish(g, &ds[static_cast<size_t>(round / 4) % ds.size()]) == N60_STATUS_OK, "publish phase-mode bass");
            }
            if (round == 6) n60_graph_invalidate_history(g);
            for (uint32_t c = 0; c < C; c++) {
                for (uint32_t i = 0; i < N; i++) {
                    seed = seed * 1664525u + 1013904223u;
                    buf[c][i] = 0.3f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                }
            }
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status s1 = N60_STATUS_OK;
            for (int k = 0; k < 8; k++) s1 = static_cast<n60_status>(s1 | n60_graph_process(g, in, out, k == 3 ? 1 : N));
            armed = false;
            CHECK(s1 == N60_STATUS_OK, "process phase-mode bass");
            CHECK(allocs == 0 && frees == 0, "phase-mode bass rate %.0f round %d: allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // E14 S2: UPMIX (ABI v60) on a 5.1 layout at the eight standard rates: the engine's frames (FFTs, mask, decorrelators), the
    // pass-through detector and crossfade (a burst on the centre lane), a live strength post, the history reset and a
    // republish, with callbacks that cross hop edges at odd sizes.
    for (double rate : rates) {
        constexpr uint32_t CH = 6, N = 1024;
        const float up[8] = {0.5f, 7, N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_RIGHT, N60_ROLE_FRONT_CENTER, N60_ROLE_LFE,
                             N60_ROLE_SIDE_LEFT, N60_ROLE_SIDE_RIGHT};
        const float gain[1] = {0.9f};
        n60_stage_desc st[2] = {stage(N60_STAGE_UPMIX, 1, 0, up, 8), stage(N60_STAGE_GAIN, 2, N60_LANE_ALL, gain, 1)};
        st[0].laneMask = 0x3F;
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = CH;
        d.stages = st;
        d.stageCount = 2;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build UPMIX graph at %.0f", rate);
        if (g == nullptr) continue;
        { n60_rebuild_options instant{sizeof instant, 0.0f, 0.0f, 0}; n60_graph_set_rebuild_options(g, &instant); }
        static float ub[CH][N], uo[CH][N];
        const float *in[CH];
        float *out[CH];
        for (uint32_t c = 0; c < CH; c++) { in[c] = ub[c]; out[c] = uo[c]; }
        uint32_t seed = 5;
        const uint32_t frames = static_cast<uint32_t>(rate * 0.25);
        for (int round = 0; round < 6; round++) {
            if (round == 3) CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "republish UPMIX");
            n60_param_record rec = {1, 0, 0.2f * static_cast<float>(round % 5), 0};
            CHECK(n60_graph_post_params(g, &rec, 1) == N60_STATUS_OK, "post UPMIX strength");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status rs = N60_STATUS_OK;
            if (round == 4) n60_graph_invalidate_history(g);
            for (uint32_t done = 0, k = 0; done < frames; k++) {
                const uint32_t n = std::min<uint32_t>(frames - done, 1 + (k * 397u) % N);
                for (uint32_t c = 0; c < CH; c++) {
                    for (uint32_t i = 0; i < n; i++) {
                        seed = seed * 1664525u + 1013904223u;
                        const float v = 0.3f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                        ub[c][i] = c < 2 ? v : ((round == 1 || round == 5) && c == 2 ? v : 0.0f);
                    }
                }
                rs = static_cast<n60_status>(rs | n60_graph_process(g, in, out, n));
                done += n;
            }
            armed = false;
            CHECK(rs == N60_STATUS_OK, "process UPMIX");
            CHECK(allocs == 0 && frees == 0, "UPMIX rate %.0f round %d: realtime call allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // E38 S13: DYN_RESTORE (ABI v62) on stereo at the eight standard rates: the split, detectors and ceiling under bursts at
    // odd callback sizes, live Amount, band and corner posts (the corner crossfade), the readback, a reset and a republish.
    for (double rate : rates) {
        constexpr uint32_t N = 1024;
        n60_restore_settings rs0{};
        rs0.structSize = sizeof rs0;
        n60_restore_default_settings(&rs0);
        float rp[N60_RESTORE_PARAM_COUNT];
        CHECK(n60_restore_build_params(&rs0, rate, rp, N60_RESTORE_PARAM_COUNT, nullptr) == N60_STATUS_OK, "restore params");
        n60_stage_desc st[1] = {stage(N60_STAGE_DYN_RESTORE, 1, 0, rp, N60_RESTORE_PARAM_COUNT)};
        st[0].laneMask = 0x3;
        n60_graph_desc d{};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = N;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 1;
        n60_graph *g = nullptr;
        CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build DYN_RESTORE graph at %.0f", rate);
        if (g == nullptr) continue;
        static float rb[2][N], ro[2][N];
        const float *in[2] = {rb[0], rb[1]};
        float *out[2] = {ro[0], ro[1]};
        uint32_t seed = 9;
        const uint32_t frames = static_cast<uint32_t>(rate * 0.25);
        for (int round = 0; round < 6; round++) {
            if (round == 3) CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "republish DYN_RESTORE");
            n60_param_record rec[3] = {{1, 0, 0.25f * static_cast<float>(round % 5), 0},
                                       {1, 9, 50.0f + 10.0f * static_cast<float>(round), 0},
                                       {1, 11, 120.0f + 20.0f * static_cast<float>(round % 3), 0}};
            CHECK(n60_graph_post_params(g, rec, 3) == N60_STATUS_OK, "post DYN_RESTORE edits");
            allocs = 0;
            frees = 0;
            armed = true;
            n60_status ps = N60_STATUS_OK;
            if (round == 4) n60_graph_invalidate_history(g);
            for (uint32_t done = 0, k = 0; done < frames; k++) {
                const uint32_t n = std::min<uint32_t>(frames - done, 1 + (k * 397u) % N);
                for (uint32_t i = 0; i < n; i++) {
                    seed = seed * 1664525u + 1013904223u;
                    const float burst = ((done + i) / 4096) % 3 == 0 ? 0.9f : 0.05f;
                    const float v = burst * (static_cast<float>((seed >> 8) & 0xFFFF) / 32768.0f - 1.0f);
                    rb[0][i] = v;
                    rb[1][i] = -0.7f * v;
                }
                ps = static_cast<n60_status>(ps | n60_graph_process(g, in, out, n));
                done += n;
            }
            n60_restore_readback back{};
            back.structSize = sizeof back;
            const n60_status rr = n60_graph_read_restore(g, 1, &back);
            armed = false;
            CHECK(ps == N60_STATUS_OK && rr == N60_STATUS_OK, "process and read DYN_RESTORE");
            CHECK(allocs == 0 && frees == 0, "DYN_RESTORE rate %.0f round %d: allocated %ld / freed %ld", rate, round,
                  allocs.load(), frees.load());
            n60_graph_collect(g);
        }
        n60_graph_retire(g);
    }
    // E38 S18: DYN_RESTORE_HPR (ABI v64) on stereo and on three lanes with an excluded LFE at the eight standard rates: the
    // separator cascade, loudness, Contrast and ceiling at odd callback sizes, live edits, the readback, a reset and a republish.
    for (double rate : rates) {
        constexpr uint32_t N = 1024;
        for (int lfe = 0; lfe < 2; ++lfe) {
            n60_restore_hpr_settings hs{};
            hs.structSize = sizeof hs;
            n60_restore_hpr_default_settings(&hs);
            hs.excludedLanePlusOne = lfe ? 3 : 0;
            float hp[N60_RESTORE_HPR_PARAM_COUNT];
            CHECK(n60_restore_hpr_build_params(&hs, rate, hp, N60_RESTORE_HPR_PARAM_COUNT, nullptr) == N60_STATUS_OK, "restore hpr params");
            n60_stage_desc st[1] = {stage(N60_STAGE_DYN_RESTORE_HPR, 1, 0, hp, N60_RESTORE_HPR_PARAM_COUNT)};
            st[0].laneMask = lfe ? 0x7 : 0x3;
            const uint32_t ch = lfe ? 3 : 2;
            n60_graph_desc d{};
            d.structSize = sizeof d;
            d.abiVersion = N60_GRAPH_ABI_VERSION;
            d.sampleRate = rate;
            d.maxBlockFrames = N;
            d.inputChannels = d.outputChannels = ch;
            d.stages = st;
            d.stageCount = 1;
            n60_graph *g = nullptr;
            CHECK(n60_graph_build(&d, &g) == N60_STATUS_OK, "build DYN_RESTORE_HPR graph at %.0f", rate);
            if (g == nullptr) continue;
            static float rb[3][N], ro[3][N];
            const float *in[3] = {rb[0], rb[1], rb[2]};
            float *out[3] = {ro[0], ro[1], ro[2]};
            uint32_t seed = 11;
            const uint32_t frames = static_cast<uint32_t>(rate * 0.25);
            for (int round = 0; round < 6; round++) {
                if (round == 3) CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "republish DYN_RESTORE_HPR");
                n60_param_record rec[3] = {{1, 0, 0.25f * static_cast<float>(round % 5) - 0.25f, 0},
                                           {1, 1, 0.2f * static_cast<float>(round % 5), 0},
                                           {1, 8, 120.0f + 20.0f * static_cast<float>(round % 3), 0}};
                CHECK(n60_graph_post_params(g, rec, 3) == N60_STATUS_OK, "post DYN_RESTORE_HPR edits");
                allocs = 0;
                frees = 0;
                armed = true;
                n60_status ps = N60_STATUS_OK;
                if (round == 4) n60_graph_invalidate_history(g);
                for (uint32_t done = 0, k = 0; done < frames; k++) {
                    const uint32_t n = std::min<uint32_t>(frames - done, 1 + (k * 397u) % N);
                    for (uint32_t i = 0; i < n; i++) {
                        seed = seed * 1664525u + 1013904223u;
                        const float burst = ((done + i) / 4096) % 3 == 0 ? 0.9f : 0.05f;
                        const float v = burst * (static_cast<float>((seed >> 8) & 0xFFFF) / 32768.0f - 1.0f);
                        rb[0][i] = v;
                        rb[1][i] = -0.7f * v;
                        rb[2][i] = 0.3f * v;
                    }
                    ps = static_cast<n60_status>(ps | n60_graph_process(g, in, out, n));
                    done += n;
                }
                n60_restore_readback back{};
                back.structSize = sizeof back;
                const n60_status rr = n60_graph_read_restore(g, 1, &back);
                armed = false;
                CHECK(ps == N60_STATUS_OK && rr == N60_STATUS_OK, "process and read DYN_RESTORE_HPR");
                CHECK(allocs == 0 && frees == 0, "DYN_RESTORE_HPR rate %.0f lfe %d round %d: allocated %ld / freed %ld", rate, lfe, round,
                      allocs.load(), frees.load());
                n60_graph_collect(g);
            }
            n60_graph_retire(g);
        }
    }
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("n60core allocation hook: realtime path allocates nothing");
    return 0;
}
