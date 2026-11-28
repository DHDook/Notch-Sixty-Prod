/* E23 K1b: the realtime callbacks of both bridges allocate and free nothing. Hooks the malloc logger, arms it around
 * the IOProcs (capture and output, stereo bridge and N-channel bridge, graph attached) and requires zero allocations and
 * frees at the eight standard rates. Setup (create, attach) is control-thread work and may allocate. */
#include <malloc/malloc.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "N60LiveNChannelBridge.h"
#include "N60RealtimeAudioBridge.h"
#include "bridge_graph_attach.h"

#define MAXB 256u
static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

typedef void(malloc_logger_fn)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern malloc_logger_fn *malloc_logger;
static atomic_int armed;
static atomic_long events;
static void logger(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t result, uint32_t skip) {
    (void)type; (void)a1; (void)a2; (void)a3; (void)result; (void)skip;
    if (atomic_load(&armed)) atomic_fetch_add(&events, 1);
}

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


static void stereoCase(double rate) {
    N60RealtimeAudioBridge *bridge = N60RealtimeAudioBridgeCreate(MAXB * 16u);
    CHECK(bridge != NULL, "stereo bridge");
    if (bridge == NULL) return;
    n60_graph *graph = n60AttachUnityGraph(bridge, rate, MAXB);
    CHECK(graph != NULL, "stereo attach at %.0f", rate);
    N60RealtimeAudioBridgeConfigureOutputGate(bridge, 0u, 0u);
    static float in[MAXB * 2u], out[MAXB * 2u];
    for (uint32_t i = 0; i < MAXB * 2u; ++i) in[i] = 0.3f * sinf(0.05f * (float)i);
    AudioBufferList inList = {0}, outList = {0};
    inList.mNumberBuffers = outList.mNumberBuffers = 1;
    inList.mBuffers[0].mNumberChannels = outList.mBuffers[0].mNumberChannels = 2;
    inList.mBuffers[0].mDataByteSize = outList.mBuffers[0].mDataByteSize = sizeof in;
    inList.mBuffers[0].mData = in;
    outList.mBuffers[0].mData = out;
    AudioTimeStamp ts = {0};
    for (int i = 0; i < 4; ++i) {  /* warm-up outside the armed window */
        N60CaptureIOProc(0, &ts, &inList, &ts, &outList, &ts, bridge);
        N60OutputIOProc(0, &ts, &inList, &ts, &outList, &ts, bridge);
    }
    atomic_store(&events, 0);
    atomic_store(&armed, 1);
    for (int i = 0; i < 64; ++i) {
        N60CaptureIOProc(0, &ts, &inList, &ts, &outList, &ts, bridge);
        N60OutputIOProc(0, &ts, &inList, &ts, &outList, &ts, bridge);
    }
    atomic_store(&armed, 0);
    CHECK(atomic_load(&events) == 0, "stereo bridge callbacks allocated or freed %ld times at %.0f", atomic_load(&events), rate);
    N60RealtimeAudioBridgeDestroy(bridge);
}

static void nChannelCase(double rate) {
    N60LiveNChannelRenderGraph g = makeGraph(rate);
    AudioChannelDescription desc[2] = {{kAudioChannelLabel_Left, 0, {0, 0, 0}}, {kAudioChannelLabel_Right, 0, {0, 0, 0}}};
    N60ProgramInputMap map = {0};
    CHECK(N60ProgramInputMapCompile(desc, 2u, g.programLayout, &map), "input map");
    N60LiveNChannelBridge *b = N60LiveNChannelBridgeCreate(16384u, map, g, 0u, 1u);
    CHECK(b != NULL, "n-channel bridge");
    if (b == NULL) return;
    n60_graph_desc gd;
    memset(&gd, 0, sizeof gd);
    gd.structSize = sizeof gd;
    gd.abiVersion = N60_GRAPH_ABI_VERSION;
    gd.sampleRate = rate;
    gd.maxBlockFrames = MAXB;
    gd.inputChannels = gd.outputChannels = 2;
    n60_graph *graph = NULL;
    CHECK(n60_graph_build(&gd, &graph) == N60_STATUS_OK && graph, "graph build");
    CHECK(graph != NULL && N60LiveNChannelBridgeAttachGraph(b, graph, 2u, MAXB), "n-channel attach");
    static float in[MAXB * 2u], out[MAXB * 2u];
    for (uint32_t i = 0; i < MAXB * 2u; ++i) in[i] = 0.3f * sinf(0.05f * (float)i);
    AudioBufferList inList = {0}, outList = {0}, unused = {0};
    inList.mNumberBuffers = outList.mNumberBuffers = 1;
    inList.mBuffers[0].mNumberChannels = outList.mBuffers[0].mNumberChannels = 2;
    inList.mBuffers[0].mDataByteSize = outList.mBuffers[0].mDataByteSize = sizeof in;
    inList.mBuffers[0].mData = in;
    outList.mBuffers[0].mData = out;
    AudioTimeStamp ts = {0};
    for (int i = 0; i < 4; ++i) {
        N60LiveNChannelCaptureIOProc(0, &ts, &inList, &ts, &unused, &ts, b);
        N60LiveNChannelOutputIOProc(0, &ts, &unused, &ts, &outList, &ts, b);
    }
    atomic_store(&events, 0);
    atomic_store(&armed, 1);
    for (int i = 0; i < 64; ++i) {
        N60LiveNChannelCaptureIOProc(0, &ts, &inList, &ts, &unused, &ts, b);
        N60LiveNChannelOutputIOProc(0, &ts, &unused, &ts, &outList, &ts, b);
    }
    atomic_store(&armed, 0);
    CHECK(atomic_load(&events) == 0, "n-channel bridge callbacks allocated or freed %ld times at %.0f", atomic_load(&events), rate);
    N60LiveNChannelBridgeDestroy(b);
    n60_graph_retire(graph);
}

int main(void) {
    malloc_logger = logger;
    /* The hook must see an allocation, or a zero count would prove nothing. */
    atomic_store(&events, 0);
    atomic_store(&armed, 1);
    void *volatile probe = malloc(4096);
    ((volatile char *)probe)[0] = 1;
    free(probe);
    atomic_store(&armed, 0);
    CHECK(atomic_load(&events) > 0, "the malloc hook did not see a probe allocation");
    for (size_t r = 0; r < sizeof kRates / sizeof kRates[0]; ++r) {
        stereoCase(kRates[r]);
        nChannelCase(kRates[r]);
    }
    malloc_logger = NULL;
    if (failures) { fprintf(stderr, "%d failures\n", failures); return 1; }
    puts("harness_e23_bridge_alloc OK");
    return 0;
}
