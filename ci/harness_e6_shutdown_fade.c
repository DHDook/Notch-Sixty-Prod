/* E6 S9c2: behavioural harness for the live bridge shutdown fade. At the eight standard rates,
 * a stereo N-channel bridge in steady state is asked for a 20 ms shutdown fade. The output must
 * ramp to exact silence with no step larger than a few times the per-frame slope (no click),
 * stay silent afterwards, and report completion to the control plane only once silent. A bridge
 * that was never asked to fade must be unaffected.
 *
 * E38 I6 fix: the processing-off hold (session kept running, output silent) ramps every lane to exact silence over
 * 50 ms with no step, stays silent, ramps back to the program level when released, and a shutdown fade latched while
 * held never rises. The binaural bridge's per-frame gain follows the same hold.
 *
 * E30 S5: a volume change glides over 50 ms in both bridges, and never adds a ramp at start-up or a rise at shutdown.
 * (The binaural bridge's own IOProcs are driven in ProcessingOffBinauralHoldTests.) */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "N60LiveNChannelBridge.h"
#include "N60BinauralHeadphoneBridge.h"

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

/* Drives one block of constant input and writes the left output into dst. */
static void block(N60LiveNChannelBridge *b, uint32_t frames, float *dst) {
    float in[MAXB * 2u], out[MAXB * 2u];
    for (uint32_t i = 0; i < frames * 2u; ++i) in[i] = 0.4f;
    memset(out, 0, sizeof out);
    AudioBufferList inList = {0}, outList = {0}, unused = {0};
    inList.mNumberBuffers = 1;
    inList.mBuffers[0].mNumberChannels = 2;
    inList.mBuffers[0].mDataByteSize = frames * 2u * sizeof(float);
    inList.mBuffers[0].mData = in;
    outList.mNumberBuffers = 1;
    outList.mBuffers[0].mNumberChannels = 2;
    outList.mBuffers[0].mDataByteSize = frames * 2u * sizeof(float);
    outList.mBuffers[0].mData = out;
    AudioTimeStamp ts = {0};
    N60LiveNChannelCaptureIOProc(0, &ts, &inList, &ts, &unused, &ts, b);
    N60LiveNChannelOutputIOProc(0, &ts, &unused, &ts, &outList, &ts, b);
    for (uint32_t i = 0; i < frames; ++i) dst[i] = out[i * 2u];
}

/* Runs blocks until `frames` frames have passed; checks the left output moves monotonically towards `target` with no
 * step above 4x the per-frame slope, and returns the frame at which it first reached `target` within 1e-6 (0: never). */
static uint32_t rampTo(N60LiveNChannelBridge *b, float from, float target, uint32_t fadeFrames, uint32_t frames,
                       double rate, const char *what) {
    float buf[MAXB];
    const float slope = fabsf(from - target) / (float)fadeFrames;
    float prev = from, maxStep = 0.0f;
    uint32_t reachedAt = 0, total = 0;
    bool wrongWay = false;
    while (total < frames) {
        block(b, MAXB, buf);
        for (uint32_t i = 0; i < MAXB; ++i) {
            const float step = buf[i] - prev;
            if (target < from ? step > 1e-4f : step < -1e-4f) wrongWay = true;
            if (fabsf(step) > maxStep) maxStep = fabsf(step);
            if (fabsf(buf[i] - target) < 1e-6f && reachedAt == 0u) reachedAt = total + i + 1u;
            prev = buf[i];
        }
        total += MAXB;
    }
    CHECK(!wrongWay, "%s: output moved away from the target at %.0f", what, rate);
    CHECK(maxStep < 4.0f * slope + 1e-4f, "%s: step %.6f vs slope %.6f at %.0f", what, maxStep, slope, rate);
    CHECK(fabsf(prev - target) < 1e-6f, "%s: ended at %.6f, want %.6f at %.0f", what, prev, target, rate);
    return reachedAt;
}

static void processingOffHoldCase(N60LiveNChannelBridge *b, double rate, float level) {
    const uint32_t fadeFrames = (uint32_t)(rate * 0.050);
    const uint32_t budget = fadeFrames + 4u * MAXB;
    float gain = -1.0f;
    CHECK(!N60LiveNChannelBridgeProcessingOffHoldGain(b, &gain) && gain == 1.0f, "unheld gain %.3f at %.0f", gain, rate);

    N60LiveNChannelBridgeSetProcessingOffHold(b, true, fadeFrames);
    uint32_t at = rampTo(b, level, 0.0f, fadeFrames, budget, rate, "hold");
    CHECK(at != 0u && at <= fadeFrames + MAXB, "silent at %u of %u at %.0f", at, fadeFrames, rate);
    at = rampTo(b, 0.0f, 0.0f, fadeFrames, 50u * MAXB, rate, "held");
    CHECK(at == 1u, "the held session stays silent at %.0f", rate);
    CHECK(N60LiveNChannelBridgeProcessingOffHoldGain(b, &gain) && gain == 0.0f, "held gain %.3f at %.0f", gain, rate);
    CHECK(!N60LiveNChannelBridgeShutdownFadeComplete(b), "a hold is not a shutdown at %.0f", rate);

    N60LiveNChannelBridgeSetProcessingOffHold(b, false, fadeFrames);
    float buf[MAXB];
    float prev = 0.0f, maxStep = 0.0f;
    bool fell = false;
    for (uint32_t total = 0; total < budget; total += MAXB) {
        block(b, MAXB, buf);
        for (uint32_t i = 0; i < MAXB; ++i) {
            if (buf[i] < prev - 1e-4f) fell = true;
            if (fabsf(buf[i] - prev) > maxStep) maxStep = fabsf(buf[i] - prev);
            prev = buf[i];
        }
    }
    CHECK(!fell, "resume fell at %.0f", rate);
    CHECK(maxStep < 4.0f * level / (float)fadeFrames + 1e-4f, "resume step %.6f at %.0f", maxStep, rate);
    CHECK(fabsf(prev - level) < 1e-4f, "resumed to %.4f, want %.4f at %.0f", prev, level, rate);

    /* A reset keeps the wanted state, with no ramp. */
    N60LiveNChannelBridgeSetProcessingOffHold(b, true, fadeFrames);
    block(b, MAXB, buf);
    CHECK(N60LiveNChannelBridgeReset(b), "reset at %.0f", rate);
    CHECK(N60LiveNChannelBridgeProcessingOffHoldGain(b, &gain) && gain == 0.0f, "reset held gain %.3f at %.0f", gain, rate);
    N60LiveNChannelBridgeSetProcessingOffHold(b, false, 0u);
    block(b, MAXB, buf);
    CHECK(!N60LiveNChannelBridgeProcessingOffHoldGain(b, &gain) && gain == 1.0f, "released gain %.3f at %.0f", gain, rate);

    /* Held again, then a shutdown fade (Quit while processing is off): nothing rises. */
    N60LiveNChannelBridgeSetProcessingOffHold(b, true, 0u);
    block(b, MAXB, buf);
    CHECK(buf[MAXB - 1u] == 0.0f && buf[0] == 0.0f, "immediate hold at %.0f", rate);
    N60LiveNChannelBridgeRequestShutdownFade(b, (uint32_t)(rate * 0.020));
    at = rampTo(b, 0.0f, 0.0f, fadeFrames, (uint32_t)(rate * 0.020) + 4u * MAXB, rate, "held shutdown");
    CHECK(at == 1u, "held shutdown stays silent at %.0f", rate);
    CHECK(N60LiveNChannelBridgeShutdownFadeComplete(b), "held shutdown completes at %.0f", rate);
}

/* The binaural bridge's per-frame gain: the callback-owned part only, on a zeroed bridge (no IO, no runtimes). */
static void binauralHoldCase(double rate) {
    N60BinauralHeadphoneBridge *b = calloc(1, sizeof *b);
    CHECK(b != NULL, "binaural alloc");
    if (!b) return;
    b->processingOffHoldRamp.currentGain = b->processingOffHoldRamp.startGain = b->processingOffHoldRamp.targetGain = 1.0f;
    const uint32_t fadeFrames = (uint32_t)(rate * 0.050);
    N60BinauralHeadphoneBridgeLatchProcessingOffHold(b);
    CHECK(N60BinauralHeadphoneNextOutputGain(b, 0.5f) == 0.5f, "unheld binaural gain at %.0f", rate);

    N60BinauralHeadphoneBridgeSetProcessingOffHold(b, true, fadeFrames);
    N60BinauralHeadphoneBridgeLatchProcessingOffHold(b);
    float prev = 0.5f, maxStep = 0.0f;
    bool rose = false;
    for (uint32_t i = 0; i < fadeFrames; ++i) {
        const float g = N60BinauralHeadphoneNextOutputGain(b, 0.5f);
        if (g > prev + 1e-6f) rose = true;
        if (fabsf(g - prev) > maxStep) maxStep = fabsf(g - prev);
        prev = g;
    }
    CHECK(!rose && prev == 0.0f, "binaural hold ends at %.6f at %.0f", prev, rate);
    CHECK(maxStep < 2.0f * 0.5f / (float)fadeFrames + 1e-6f, "binaural step %.6f at %.0f", maxStep, rate);
    for (int i = 0; i < 1000; ++i) CHECK(N60BinauralHeadphoneNextOutputGain(b, 0.5f) == 0.0f, "held binaural at %.0f", rate);

    /* A release half-way through a new hold ramp starts from the gain reached: no step. */
    N60BinauralHeadphoneBridgeSetProcessingOffHold(b, false, fadeFrames);
    N60BinauralHeadphoneBridgeLatchProcessingOffHold(b);
    for (uint32_t i = 0; i < fadeFrames / 2u; ++i) prev = N60BinauralHeadphoneNextOutputGain(b, 0.5f);
    N60BinauralHeadphoneBridgeSetProcessingOffHold(b, true, fadeFrames);
    N60BinauralHeadphoneBridgeLatchProcessingOffHold(b);
    const float next = N60BinauralHeadphoneNextOutputGain(b, 0.5f);
    CHECK(fabsf(next - prev) < 2.0f * 0.5f / (float)fadeFrames + 1e-6f, "reversal step %.6f at %.0f", next - prev, rate);

    /* Reset keeps the wanted state with no ramp; the immediate form (before IO) jumps. */
    N60BinauralHeadphoneBridgeSetProcessingOffHoldImmediate(b, false);
    CHECK(N60BinauralHeadphoneNextOutputGain(b, 0.5f) == 0.5f, "immediate release at %.0f", rate);
    N60BinauralHeadphoneBridgeSetProcessingOffHoldImmediate(b, true);
    CHECK(N60BinauralHeadphoneNextOutputGain(b, 0.5f) == 0.0f, "immediate hold at %.0f", rate);
    free(b);
}

static N60LiveNChannelBridge *makeBridge(double rate, n60_graph **graphOut) {
    *graphOut = NULL;
    N60LiveNChannelRenderGraph g = makeGraph(rate);
    AudioChannelDescription desc[2] = {{kAudioChannelLabel_Left, 0, {0, 0, 0}},
                                        {kAudioChannelLabel_Right, 0, {0, 0, 0}}};
    N60ProgramInputMap map = {0};
    CHECK(N60ProgramInputMapCompile(desc, 2u, g.programLayout, &map), "input map at %.0f", rate);
    N60LiveNChannelBridge *b = N60LiveNChannelBridgeCreate(16384u, map, g, 0u, 1u);
    CHECK(b != NULL, "bridge at %.0f", rate);
    if (!b) return NULL;
    n60_graph_desc gd;
    memset(&gd, 0, sizeof gd);
    gd.structSize = sizeof gd;
    gd.abiVersion = N60_GRAPH_ABI_VERSION;
    gd.sampleRate = rate;
    gd.maxBlockFrames = MAXB;
    gd.inputChannels = gd.outputChannels = 2;
    CHECK(n60_graph_build(&gd, graphOut) == N60_STATUS_OK && *graphOut, "graph build");
    if (!*graphOut) { N60LiveNChannelBridgeDestroy(b); return NULL; }
    CHECK(N60LiveNChannelBridgeAttachGraph(b, *graphOut, 2u, MAXB), "attach");
    return b;
}

/* E38 G35: a Quit (shutdown fade) latched part-way through a hold ramp never lifts the output: it keeps falling to
 * exact silence and completes. */
static void shutdownMidHoldRampCase(double rate) {
    n60_graph *graph = NULL;
    N60LiveNChannelBridge *b = makeBridge(rate, &graph);
    if (!b) return;
    float buf[MAXB], level = 0.0f;
    for (int i = 0; i < 400; ++i) { block(b, MAXB, buf); level = buf[MAXB - 1u]; }
    const uint32_t holdFrames = (uint32_t)(rate * 0.050), shutdownFrames = (uint32_t)(rate * 0.020);
    N60LiveNChannelBridgeSetProcessingOffHold(b, true, holdFrames);
    float prev = level;
    bool rose = false;
    for (uint32_t total = 0; total < holdFrames / 2u; total += MAXB) {
        block(b, MAXB, buf);
        for (uint32_t i = 0; i < MAXB; ++i) { if (buf[i] > prev + 1e-4f) rose = true; prev = buf[i]; }
    }
    CHECK(prev > 0.0f && prev < level, "mid ramp at %.4f of %.4f at %.0f", prev, level, rate);
    N60LiveNChannelBridgeRequestShutdownFade(b, shutdownFrames);
    for (uint32_t total = 0; total < holdFrames + shutdownFrames + 4u * MAXB; total += MAXB) {
        block(b, MAXB, buf);
        for (uint32_t i = 0; i < MAXB; ++i) { if (buf[i] > prev + 1e-4f) rose = true; prev = buf[i]; }
    }
    CHECK(!rose, "output rose after a shutdown latched mid hold ramp at %.0f", rate);
    CHECK(prev == 0.0f, "not silent at %.6f at %.0f", prev, rate);
    CHECK(N60LiveNChannelBridgeShutdownFadeComplete(b), "mid-ramp shutdown completes at %.0f", rate);
    N60LiveNChannelBridgeDestroy(b);
    n60_graph_retire(graph);
}

/* One block: every step within `limit`, never against `direction` (-1 falls, 1 rises, 0 either). Returns the last sample. */
static float glideBlock(N60LiveNChannelBridge *b, float prev, float limit, int direction, double rate, const char *what) {
    float buf[MAXB], maxStep = 0.0f;
    bool wrongWay = false;
    block(b, MAXB, buf);
    for (uint32_t i = 0; i < MAXB; ++i) {
        const float step = buf[i] - prev;
        if (fabsf(step) > maxStep) maxStep = fabsf(step);
        if (direction != 0 && step * (float)direction < -1e-7f) wrongWay = true;
        prev = buf[i];
    }
    CHECK(maxStep <= limit + 1e-6f, "%s: step %.8f over %.8f at %.0f", what, maxStep, limit, rate);
    CHECK(!wrongWay, "%s: moved the wrong way at %.0f", what, rate);
    return prev;
}

/* A whole rise to `target` output: no step above its own slope, still short of the target one block before its own
 * length (so a rise at the falling length fails here), and exactly on it at the end. */
static float riseToEnd(N60LiveNChannelBridge *b, float prev, float limit, float target, uint32_t rise, double rate,
                       const char *what) {
    for (uint32_t i = 0; i < rise / MAXB - 1u; ++i) prev = glideBlock(b, prev, limit, 1, rate, what);
    CHECK(prev < target, "%s: at its end early, %.8f at %.0f", what, prev, rate);
    for (uint32_t i = 0; i < 2u; ++i) prev = glideBlock(b, prev, limit, 1, rate, what);
    CHECK(prev == target, "%s ends at %.8f at %.0f", what, prev, rate);
    return prev;
}

static void outputGainGlideCase(double rate) {
    n60_graph *graph = NULL;
    N60LiveNChannelBridge *b = makeBridge(rate, &graph);
    if (!b) return;
    const uint32_t frames = n60_host_gain_ramp_frames(rate);
    const uint32_t rise = frames * N60_HOST_GAIN_RISE_FACTOR;  /* E30 G23: up is slower than down */
    const uint32_t blocks = frames / MAXB + 1u, riseBlocks = rise / MAXB + 1u;
    /* Set before IO: the first block plays at that gain (0.4 in, gain 0.5), with no glide from 1. */
    N60LiveNChannelBridgeSetOutputGainImmediate(b, 0.5f);
    float buf[MAXB];
    for (int i = 0; i < 4; ++i) {
        block(b, MAXB, buf);
        for (uint32_t k = 0; k < MAXB; ++k) {
            CHECK(buf[k] <= 0.2f + 1e-6f, "start-up above its gain: %.6f at %.0f", buf[k], rate);
        }
    }
    CHECK(fabsf(buf[MAXB - 1u] - 0.2f) < 1e-6f, "start-up level %.6f at %.0f", buf[MAXB - 1u], rate);

    /* Up to 1, down to 0.1, and turned round half-way: no step above the ramp's own slope, and an exact end. */
    float prev = 0.2f;
    N60LiveNChannelBridgeSetOutputGain(b, 1.0f);
    prev = riseToEnd(b, prev, 0.4f * 0.5f / (float)rise, 0.4f, rise, rate, "up");
    N60LiveNChannelBridgeSetOutputGain(b, 0.1f);
    for (uint32_t i = 0; i < blocks / 2u; ++i) prev = glideBlock(b, prev, 0.4f * 0.9f / (float)frames, -1, rate, "down");
    CHECK(prev > 0.05f && prev < 0.4f, "half-way at %.4f at %.0f", prev, rate);
    N60LiveNChannelBridgeSetOutputGain(b, 1.0f);
    prev = riseToEnd(b, prev, 0.4f * 0.9f / (float)rise, 0.4f, rise, rate, "turned");

    /* A volume change during the processing-off hold stays silent, and is there when the hold lets go. */
    N60LiveNChannelBridgeSetProcessingOffHold(b, true, 0u);
    block(b, MAXB, buf);
    N60LiveNChannelBridgeSetOutputGain(b, 0.5f);
    for (uint32_t i = 0; i < blocks; ++i) prev = glideBlock(b, 0.0f, 0.0f, 0, rate, "held");
    N60LiveNChannelBridgeSetProcessingOffHold(b, false, frames);
    for (uint32_t i = 0; i < blocks; ++i) prev = glideBlock(b, prev, 0.2f / (float)frames, 1, rate, "released");
    CHECK(fabsf(prev - 0.2f) < 1e-6f, "released to %.6f at %.0f", prev, rate);

    /* A reset drops a glide in progress. */
    N60LiveNChannelBridgeSetOutputGain(b, 1.0f);
    block(b, MAXB, buf);
    CHECK(N60LiveNChannelBridgeReset(b), "reset at %.0f", rate);
    CHECK(b->outputGainRamp.currentGain == 1.0f && b->outputGainRamp.remainingFrames == 0u, "reset gain at %.0f", rate);
    for (int i = 0; i < 4; ++i) block(b, MAXB, buf);
    CHECK(buf[MAXB - 1u] == 0.4f, "after reset %.6f at %.0f", buf[MAXB - 1u], rate);

    /* Quit part-way up a glide, and a louder volume asked for after it: the output only falls, to silence. */
    N60LiveNChannelBridgeSetOutputGain(b, 0.25f);
    prev = 0.4f;
    for (uint32_t i = 0; i < blocks; ++i) prev = glideBlock(b, prev, 0.4f * 0.75f / (float)frames, -1, rate, "quieter");
    N60LiveNChannelBridgeSetOutputGain(b, 1.0f);
    for (uint32_t i = 0; i < riseBlocks / 2u; ++i) prev = glideBlock(b, prev, 0.4f * 0.75f / (float)rise, 1, rate, "louder");
    const uint32_t shutdownFrames = (uint32_t)(rate * 0.020);
    N60LiveNChannelBridgeRequestShutdownFade(b, shutdownFrames);
    const float slope = prev / (float)shutdownFrames;
    prev = glideBlock(b, prev, slope, -1, rate, "quit");
    N60LiveNChannelBridgeSetOutputGain(b, 0.9f);
    for (uint32_t i = 0; i < blocks; ++i) prev = glideBlock(b, prev, slope, -1, rate, "quit, louder");
    CHECK(prev == 0.0f && N60LiveNChannelBridgeShutdownFadeComplete(b), "quit ends at %.6f at %.0f", prev, rate);
    N60LiveNChannelBridgeDestroy(b);
    n60_graph_retire(graph);
}

int main(void) {
    for (size_t r = 0; r < sizeof kRates / sizeof kRates[0]; ++r) {
        const double rate = kRates[r];
        n60_graph *graph = NULL;
        N60LiveNChannelBridge *b = makeBridge(rate, &graph);
        if (!b) continue;
        float buf[MAXB];
        float level = 0.0f;
        for (int i = 0; i < 400; ++i) { block(b, MAXB, buf); level = buf[MAXB - 1u]; }
        CHECK(level > 0.2f, "steady level %.3f at %.0f", level, rate);
        processingOffHoldCase(b, rate, level);
        N60LiveNChannelBridgeDestroy(b);
        n60_graph_retire(graph);
        binauralHoldCase(rate);
        shutdownMidHoldRampCase(rate);
        outputGainGlideCase(rate);
    }

    for (size_t r = 0; r < sizeof kRates / sizeof kRates[0]; ++r) {
        const double rate = kRates[r];
        N60LiveNChannelRenderGraph g = makeGraph(rate);
        AudioChannelDescription desc[2] = {{kAudioChannelLabel_Left, 0, {0, 0, 0}},
                                            {kAudioChannelLabel_Right, 0, {0, 0, 0}}};
        N60ProgramInputMap map = {0};
        CHECK(N60ProgramInputMapCompile(desc, 2u, g.programLayout, &map), "input map at %.0f", rate);
        N60LiveNChannelBridge *b = N60LiveNChannelBridgeCreate(16384u, map, g, 0u, 1u);
        CHECK(b != NULL, "bridge at %.0f", rate);
        if (!b) continue;

        /* E23 K1b: the graph is the only renderer; attach a unity graph. */
        n60_graph_desc gd;
        memset(&gd, 0, sizeof gd);
        gd.structSize = sizeof gd;
        gd.abiVersion = N60_GRAPH_ABI_VERSION;
        gd.sampleRate = rate;
        gd.maxBlockFrames = MAXB;
        gd.inputChannels = gd.outputChannels = 2;
        n60_graph *graph = NULL;
        CHECK(n60_graph_build(&gd, &graph) == N60_STATUS_OK && graph, "graph build");
        if (!graph) { N60LiveNChannelBridgeDestroy(b); continue; }
        CHECK(N60LiveNChannelBridgeAttachGraph(b, graph, 2u, MAXB), "attach");

        float buf[MAXB];
        float level = 0.0f;
        for (int i = 0; i < 400; ++i) { block(b, MAXB, buf); level = buf[MAXB - 1u]; }
        CHECK(level > 0.2f, "steady level %.3f at %.0f", level, rate);
        CHECK(!N60LiveNChannelBridgeShutdownFadeComplete(b), "complete before request");

        const uint32_t fadeFrames = (uint32_t)(rate * 0.020);
        N60LiveNChannelBridgeRequestShutdownFade(b, fadeFrames);
        const float slope = level / (float)fadeFrames;
        float prev = level, maxStep = 0.0f;
        uint32_t silentAt = 0, total = 0;
        bool sawIncrease = false;
        const uint32_t budget = fadeFrames + 4u * MAXB;
        while (total < budget) {
            block(b, MAXB, buf);
            for (uint32_t i = 0; i < MAXB; ++i) {
                float step = prev - buf[i];
                if (step < -1e-4f) sawIncrease = true;
                if (fabsf(step) > maxStep) maxStep = fabsf(step);
                if (buf[i] == 0.0f && silentAt == 0u) silentAt = total + i;
                prev = buf[i];
            }
            total += MAXB;
        }
        CHECK(!sawIncrease, "output rose during fade at %.0f", rate);
        CHECK(maxStep < 4.0f * slope + 1e-4f, "step %.6f vs slope %.6f at %.0f", maxStep, slope, rate);
        CHECK(silentAt != 0u && silentAt <= fadeFrames + MAXB, "silent at %u of %u at %.0f", silentAt, fadeFrames, rate);
        CHECK(prev == 0.0f, "not silent after fade: %.6f", prev);
        CHECK(N60LiveNChannelBridgeShutdownFadeComplete(b), "completion not reported at %.0f", rate);
        {   /* E21 S12 (G33, G35): the bridge runs on the core host and feeds it each block's elapsed time. */
            n60_host_stats hs;
            n60_host_read_stats(&b->host, &hs);
            CHECK(hs.blocks > 0u && hs.deadlineBlocks == hs.blocks, "host stats %llu/%llu at %.0f",
                  (unsigned long long)hs.deadlineBlocks, (unsigned long long)hs.blocks, rate);
            CHECK(hs.graphFaults == 0u, "graph faults at %.0f", rate);
        }
        N60LiveNChannelBridgeDestroy(b);
        n60_graph_retire(graph);
        printf("rate %.0f ok\n", rate);
    }
    if (failures) { fprintf(stderr, "%d failures\n", failures); return 1; }
    puts("harness_e6_shutdown_fade OK");
    return 0;
}
