/* E21 S12 part 2 (G60): numeric checks of the N-channel bridge's gain stages, which run in n60_host_process.
 * At the eight standard rates a stereo bridge with a unity graph is driven with constant input and the output is
 * compared with the closed-form result: the startup fade ramps (k+1)/F, the master gain scales exactly, the safety
 * limiter holds the ceiling when the gained signal exceeds it, an underrun fades the available frames linearly to
 * silence, and splitting one block into two gives identical samples (fade state is carried across blocks). */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "N60LiveNChannelBridge.h"

#define MAXB 128u
static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

static N60LiveNChannelRenderGraph makeGraph(double rate) {
    const N60ProgramChannelLayout layout = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo);
    N60ProgramLaneGraphSnapshot lanes = N60ProgramLaneGraphSnapshotMakeUnity(rate, layout);
    N60ProgramLaneGraphFinalize(&lanes);
    uint32_t phys[N60_MAX_PROGRAM_CHANNELS];
    for (uint32_t i = 0; i < N60_MAX_PROGRAM_CHANNELS; ++i) phys[i] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    phys[0] = 0u;
    phys[1] = 1u;
    N60LiveNChannelOutputMap map = {0};
    N60LiveNChannelOutputMapCompile(layout, 2u, phys, false, 0u, NULL, &map);
    N60MultichannelBassManagementSnapshot bass = {0};
    N60LiveNChannelRenderGraph graph = {0};
    N60LiveNChannelRenderGraphMake(rate, layout, lanes, false, bass, map, &graph);
    return graph;
}

static N60LiveNChannelBridge *makeBridge(double rate, uint32_t startupFade, n60_graph **graphOut) {
    N60LiveNChannelRenderGraph g = makeGraph(rate);
    AudioChannelDescription desc[2] = {{kAudioChannelLabel_Left, 0, {0, 0, 0}},
                                        {kAudioChannelLabel_Right, 0, {0, 0, 0}}};
    N60ProgramInputMap map = {0};
    if (!N60ProgramInputMapCompile(desc, 2u, g.programLayout, &map)) return NULL;
    N60LiveNChannelBridge *b = N60LiveNChannelBridgeCreate(16384u, map, g, 1u, startupFade);
    if (!b) return NULL;
    n60_graph_desc gd;
    memset(&gd, 0, sizeof gd);
    gd.structSize = sizeof gd;
    gd.abiVersion = N60_GRAPH_ABI_VERSION;
    gd.sampleRate = rate;
    gd.maxBlockFrames = MAXB;
    gd.inputChannels = gd.outputChannels = 2;
    n60_graph *graph = NULL;
    if (n60_graph_build(&gd, &graph) != N60_STATUS_OK || !graph || !N60LiveNChannelBridgeAttachGraph(b, graph, 2u, MAXB)) {
        N60LiveNChannelBridgeDestroy(b);
        return NULL;
    }
    *graphOut = graph;
    return b;
}

/* Captures `captureFrames` of constant `value` (none when 0), then pulls `outFrames`; the left output goes to dst. */
static void run(N60LiveNChannelBridge *b, float value, uint32_t captureFrames, uint32_t outFrames, float *dst) {
    float in[MAXB * 2u], out[MAXB * 2u];
    for (uint32_t i = 0; i < captureFrames * 2u; ++i) in[i] = value;
    memset(out, 0, sizeof out);
    AudioBufferList inList = {0}, outList = {0}, unused = {0};
    inList.mNumberBuffers = 1;
    inList.mBuffers[0].mNumberChannels = 2;
    inList.mBuffers[0].mDataByteSize = captureFrames * 2u * sizeof(float);
    inList.mBuffers[0].mData = in;
    outList.mNumberBuffers = 1;
    outList.mBuffers[0].mNumberChannels = 2;
    outList.mBuffers[0].mDataByteSize = outFrames * 2u * sizeof(float);
    outList.mBuffers[0].mData = out;
    AudioTimeStamp ts = {0};
    if (captureFrames > 0u) N60LiveNChannelCaptureIOProc(0, &ts, &inList, &ts, &unused, &ts, b);
    N60LiveNChannelOutputIOProc(0, &ts, &unused, &ts, &outList, &ts, b);
    for (uint32_t i = 0; i < outFrames; ++i) dst[i] = out[i * 2u];
}

static void settle(N60LiveNChannelBridge *b, float value) {
    float buf[MAXB];
    for (int i = 0; i < 8; ++i) run(b, value, MAXB, MAXB, buf);
}

/* Runs until a falling gain has glided to its end (the bridge ramps it over N60_HOST_GAIN_RAMP_SECONDS). */
static void glideDown(N60LiveNChannelBridge *b, float value, double rate) {
    float buf[MAXB];
    for (uint32_t i = 0; i < n60_host_gain_ramp_frames(rate) / MAXB + 1u; ++i) run(b, value, MAXB, MAXB, buf);
}

/* The same for a rise to gain 1, which takes N60_HOST_GAIN_RISE_FACTOR times as long (E30 G23): short of `value` one
 * block before that length, exactly on it at the end. */
static void glideUpToUnity(N60LiveNChannelBridge *b, float value, double rate) {
    const uint32_t rise = n60_host_gain_ramp_frames(rate) * N60_HOST_GAIN_RISE_FACTOR;
    float buf[MAXB];
    for (uint32_t i = 0; i < rise / MAXB - 1u; ++i) run(b, value, MAXB, MAXB, buf);
    CHECK(buf[MAXB - 1u] < value, "rise at its end early: %.8f at %.0f", buf[MAXB - 1u], rate);
    for (uint32_t i = 0; i < 2u; ++i) run(b, value, MAXB, MAXB, buf);
    CHECK(buf[MAXB - 1u] == value, "rise ends at %.8f at %.0f", buf[MAXB - 1u], rate);
}

int main(void) {
    for (size_t r = 0; r < sizeof kRates / sizeof kRates[0]; ++r) {
        const double rate = kRates[r];
        float buf[MAXB], buf2[MAXB];
        n60_graph *graph = NULL;
        N60LiveNChannelBridge *b = makeBridge(rate, 1u, &graph);
        CHECK(b != NULL, "bridge at %.0f", rate);
        if (!b) continue;

        /* Master gain: exact scale, no limiter involvement. */
        settle(b, 0.8f);
        N60LiveNChannelBridgeSetOutputGain(b, 0.5f);
        glideDown(b, 0.8f, rate);
        run(b, 0.8f, MAXB, MAXB, buf);
        for (uint32_t i = 0; i < MAXB; ++i) CHECK(fabsf(buf[i] - 0.4f) < 1e-5f, "master 0.5: %.6f at %u, %.0f", buf[i], i, rate);
        N60LiveNChannelBridgeSetOutputGain(b, 0.0f);
        glideDown(b, 0.8f, rate);
        run(b, 0.8f, MAXB, MAXB, buf);
        for (uint32_t i = 0; i < MAXB; ++i) CHECK(buf[i] == 0.0f, "master 0 not silent at %.0f", rate);

        /* Master gain with the limiter engaged: gained signal above the ceiling is held at it, and counted. */
        N60LiveNChannelBridgeSetOutputGain(b, 1.0f);
        glideUpToUnity(b, 0.8f, rate);
        const uint64_t engagedBefore = N60LiveNChannelBridgeGetSnapshot(b).safetyLimiterEngagedSamples;
        run(b, 1.5f, MAXB, MAXB, buf);
        float peak = 0.0f;
        for (uint32_t i = 0; i < MAXB; ++i) if (fabsf(buf[i]) > peak) peak = fabsf(buf[i]);
        CHECK(peak <= N60_LIVE_SAFETY_LIMITER_CEILING + 1e-6f, "limiter peak %.6f at %.0f", peak, rate);
        CHECK(fabsf(buf[0] - N60_LIVE_SAFETY_LIMITER_CEILING) < 1e-5f, "limiter holds ceiling: %.6f at %.0f", buf[0], rate);
        CHECK(N60LiveNChannelBridgeGetSnapshot(b).safetyLimiterEngagedSamples > engagedBefore, "limiter count at %.0f", rate);
        /* Half gain brings 1.5 to 0.75, under the ceiling: once the limiter has released (100 ms time constant, run
         * eight of them) the scale is exact again. */
        N60LiveNChannelBridgeSetOutputGain(b, 0.5f);
        const int releaseBlocks = (int)(0.8 * rate / MAXB) + 1;
        for (int i = 0; i < releaseBlocks; ++i) run(b, 1.5f, MAXB, MAXB, buf);
        CHECK(fabsf(buf[MAXB - 1u] - 0.75f) < 1e-3f, "master 0.5 of 1.5: %.6f at %.0f", buf[MAXB - 1u], rate);
        N60LiveNChannelBridgeDestroy(b);
        n60_graph_retire(graph);

        /* Underrun: 64 frames available of 128 requested fade linearly to silence, then the gate closes. */
        b = makeBridge(rate, 1u, &graph);
        CHECK(b != NULL, "underrun bridge at %.0f", rate);
        if (!b) continue;
        settle(b, 0.4f);
        const uint32_t avail = 64u;
        run(b, 0.4f, avail, MAXB, buf);
        for (uint32_t i = 0; i < avail; ++i) {
            const float expect = 0.4f * (1.0f - (float)i / (float)avail);
            CHECK(fabsf(buf[i] - expect) < 1e-3f, "underrun fade %.6f vs %.6f at %u, %.0f", buf[i], expect, i, rate);
        }
        for (uint32_t i = avail; i < MAXB; ++i) CHECK(buf[i] == 0.0f, "underrun tail %.6f at %u, %.0f", buf[i], i, rate);
        CHECK(!N60LiveNChannelBridgeGetSnapshot(b).outputGateOpen, "gate closes after underrun at %.0f", rate);

        N60LiveNChannelBridgeDestroy(b);
        n60_graph_retire(graph);

        /* Startup fade: sample k of the first block after the gate opens is 0.4 * (k + 1) / F, in one block of 128
         * and in two of 64 alike. */
        const uint32_t F = 96u;
        for (int split = 0; split < 2; ++split) {
            b = makeBridge(rate, F, &graph);
            CHECK(b != NULL, "fade bridge at %.0f", rate);
            if (!b) break;
            float *dst = split ? buf2 : buf;
            if (split) {
                float tail[MAXB];
                run(b, 0.4f, MAXB, 64u, dst);
                run(b, 0.4f, 0u, 64u, tail);
                memcpy(dst + 64u, tail, 64u * sizeof(float));
            } else {
                run(b, 0.4f, MAXB, MAXB, dst);
            }
            for (uint32_t i = 0; i < MAXB; ++i) {
                const float expect = i < F ? 0.4f * (float)(i + 1u) / (float)F : 0.4f;
                CHECK(fabsf(dst[i] - expect) < 1e-4f, "startup fade %.6f vs %.6f at %u split %d, %.0f", dst[i], expect, i, split, rate);
            }
            N60LiveNChannelBridgeDestroy(b);
            n60_graph_retire(graph);
        }
        printf("rate %.0f ok\n", rate);
    }
    if (failures) { fprintf(stderr, "%d failures\n", failures); return 1; }
    puts("harness_e21_nchannel_gain OK");
    return 0;
}
