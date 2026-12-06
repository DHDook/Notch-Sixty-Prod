/* E35 S3 (G17): the surround-from-two-speakers render through the bridge's capture callback (N60CaptureIOProc with
 * N60RealtimeAudioBridgeConfigureProgramFoldVirtual). At the eight standard rates, with 7.1 capture buffers both
 * interleaved and one buffer per channel:
 *  - the ring wrap: the callback splits a block that crosses the end of the stereo ring into two renderer calls; the
 *    output (through a unity graph) equals one renderer fed the same programme directly, sample for sample;
 *  - the overrun: with the ring full the callback renders only the frames it can store and counts the rest in
 *    overrunFrames; the dropped frames are never rendered late (the next audio equals a renderer fed only the kept frames);
 *  - a capture buffer of another channel count is refused (unsupportedBufferLayouts) and writes nothing;
 *  - the callbacks allocate and free nothing (malloc logger armed around the IOProcs).
 * Setup (renderer, bridge, graph) is control-thread work and may allocate. */
#include <malloc/malloc.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "N60RealtimeAudioBridge.h"
#include "bridge_graph_attach.h"
#include "n60/xtc_surround.h"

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

enum { kCh = 8, kCapacity = 1000, kMaxBlock = 256, kTotal = 6000 };

static float noise(uint32_t i, uint32_t seed) {
    uint32_t x = i * 2654435761u ^ seed * 97531u;
    x ^= x >> 13;
    x *= 0x5bd1e995u;
    x ^= x >> 15;
    return (float)(x & 0xffffu) / 32768.0f - 1.0f;
}

typedef struct {
    float *early, *tail;
    uint32_t earlyTaps, tailTaps;
    n60_layout layout;
} Profile;

static Profile makeProfile(double rate) {
    Profile p;
    memset(&p, 0, sizeof p);
    n60_layout_standard(N60_LAYOUT_7_1, &p.layout);
    /* At least 4 ms of early taps: the decimated tail needs taps + 128 >= f * 256 + 72 (f - 1). */
    p.earlyTaps = (uint32_t)lround(0.004 * rate);
    if (p.earlyTaps < 256u) p.earlyTaps = 256u;
    p.tailTaps = (uint32_t)lround(0.01 * rate); /* a 10 ms late tail: the decimated convolvers run too */
    p.early = calloc((size_t)kCh * 2u * p.earlyTaps, sizeof(float));
    p.tail = calloc((size_t)kCh * 2u * p.tailTaps, sizeof(float));
    for (uint32_t i = 0; i < kCh * 2u * p.earlyTaps; ++i) {
        p.early[i] = 0.25f * noise(i, 3u) * expf(-6.0f * (float)(i % p.earlyTaps) / (float)p.earlyTaps);
    }
    for (uint32_t i = 0; i < kCh * 2u * p.tailTaps; ++i) p.tail[i] = 0.01f * noise(i, 5u);
    return p;
}

static n60_xtc_surround *makeRenderer(const Profile *p, double rate) {
    n60_binaural_profile b;
    memset(&b, 0, sizeof b);
    b.structSize = sizeof b;
    b.taps = p->earlyTaps;
    b.orientations = 1u;
    b.equalEarChannel = -1;
    b.responses = p->early;
    b.tailTaps = p->tailTaps;
    b.tailResponses = p->tail;
    n60_xtc_surround_options o;
    memset(&o, 0, sizeof o);
    o.struct_size = sizeof o;
    o.sample_rate = rate;
    o.layout = &p->layout;
    o.profile = &b;
    n60_xtc_surround *r = NULL;
    if (n60_xtc_surround_create(&o, &r) != N60_STATUS_OK) return NULL;
    return r;
}

/* The programme, interleaved 7.1. */
static float programme(uint32_t frame, uint32_t c) { return 0.2f * noise(frame * kCh + c, 11u); }

/* Direct reference: frames [from, from + n) of the programme through `r`, interleaved L,R. */
static void direct(n60_xtc_surround *r, uint32_t from, uint32_t n, float *out) {
    static float block[kMaxBlock * kCh];
    const float *ch[kCh];
    uint32_t strides[kCh];
    for (uint32_t done = 0; done < n;) {
        const uint32_t m = n - done < 64u ? n - done : 64u; /* another block size than the bridge's */
        for (uint32_t i = 0; i < m; ++i) {
            for (uint32_t c = 0; c < kCh; ++c) block[i * kCh + c] = programme(from + done + i, c);
        }
        for (uint32_t c = 0; c < kCh; ++c) {
            ch[c] = block + c;
            strides[c] = kCh;
        }
        n60_xtc_surround_process(r, ch, strides, m, out + (size_t)done * 2u);
        done += m;
    }
}

typedef struct {
    float interleaved[kMaxBlock * kCh];
    float planar[kCh][kMaxBlock];
    AudioBufferList *list;
    bool planarLayout;
} Capture;

static void fillCapture(Capture *cap, uint32_t from, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) {
        for (uint32_t c = 0; c < kCh; ++c) {
            const float v = programme(from + i, c);
            cap->interleaved[i * kCh + c] = v;
            cap->planar[c][i] = v;
        }
    }
    AudioBufferList *l = cap->list;
    if (cap->planarLayout) {
        l->mNumberBuffers = kCh;
        for (uint32_t c = 0; c < kCh; ++c) {
            l->mBuffers[c].mNumberChannels = 1u;
            l->mBuffers[c].mDataByteSize = (UInt32)(n * sizeof(float));
            l->mBuffers[c].mData = cap->planar[c];
        }
    } else {
        l->mNumberBuffers = 1u;
        l->mBuffers[0].mNumberChannels = kCh;
        l->mBuffers[0].mDataByteSize = (UInt32)(n * kCh * sizeof(float));
        l->mBuffers[0].mData = cap->interleaved;
    }
}

static float maxDiff(const float *a, const float *b, size_t n, float *peak) {
    float d = 0, p = 0;
    for (size_t i = 0; i < n; ++i) {
        const float e = fabsf(a[i] - b[i]);
        if (e > d || isnan(e)) d = isnan(e) ? INFINITY : e;
        if (fabsf(b[i]) > p) p = fabsf(b[i]);
    }
    if (peak) *peak = p;
    return d;
}

static void runCase(double rate, bool planarLayout) {
    Profile p = makeProfile(rate);
    n60_xtc_surround *viaBridge = makeRenderer(&p, rate), *reference = makeRenderer(&p, rate);
    N60RealtimeAudioBridge *bridge = N60RealtimeAudioBridgeCreate(kCapacity);
    CHECK(viaBridge && reference && bridge, "setup at %.0f", rate);
    if (!viaBridge || !reference || !bridge) return;
    CHECK(!N60RealtimeAudioBridgeConfigureProgramFoldVirtual(bridge, viaBridge, 2u), "two channels refused");
    CHECK(N60RealtimeAudioBridgeConfigureProgramFoldVirtual(bridge, viaBridge, kCh), "configure at %.0f", rate);
    CHECK(N60RealtimeAudioBridgeProgramFoldVirtual(bridge), "virtual fold reported");
    CHECK(!N60RealtimeAudioBridgeConfigureProgramFold(bridge, p.early, p.early, kCh), "a second fold is refused");
    n60_graph *graph = n60AttachUnityGraph(bridge, rate, kMaxBlock);
    CHECK(graph != NULL, "unity graph at %.0f", rate);
    N60RealtimeAudioBridgeConfigureOutputGate(bridge, 0u, 0u);

    static Capture cap;
    static union { AudioBufferList list; char bytes[sizeof(AudioBufferList) + kCh * sizeof(AudioBuffer)]; } inStore;
    cap.list = &inStore.list;
    cap.planarLayout = planarLayout;
    static float out[kMaxBlock * 2];
    AudioBufferList outList = {0};
    outList.mNumberBuffers = 1u;
    outList.mBuffers[0].mNumberChannels = 2u;
    outList.mBuffers[0].mData = out;
    AudioTimeStamp ts = {0};

    /* 1. Ring wrap. Capture then output, block sizes cycling so blocks start and end at many ring positions; every
     *    callback reads exactly what the capture wrote, so the ring holds a block at most and wraps every ~1000 frames. */
    static float got[kTotal * 2], want[kTotal * 2];
    static const uint32_t sizes[] = {96u, 160u, 37u, 256u, 128u, 211u, 64u, 17u};
    uint32_t at = 0, wraps = 0, k = 0;
    atomic_store(&events, 0);
    while (at < kTotal) {
        uint32_t n = sizes[k++ % 8u];
        if (n > kTotal - at) n = kTotal - at;
        if ((at % kCapacity) + n > kCapacity) ++wraps;
        fillCapture(&cap, at, n);
        outList.mBuffers[0].mDataByteSize = (UInt32)(n * 2u * sizeof(float));
        atomic_store(&armed, 1);
        N60CaptureIOProc(0, &ts, cap.list, &ts, &outList, &ts, bridge);
        N60OutputIOProc(0, &ts, cap.list, &ts, &outList, &ts, bridge);
        atomic_store(&armed, 0);
        memcpy(got + (size_t)at * 2u, out, n * 2u * sizeof(float));
        at += n;
    }
    direct(reference, 0, kTotal, want);
    float peak = 0;
    const float d = maxDiff(got, want, (size_t)kTotal * 2u, &peak);
    CHECK(wraps >= 5u, "only %u ring wraps at %.0f", wraps, rate);
    CHECK(peak > 1e-3f, "silent reference at %.0f", rate);
    CHECK(d <= 1e-6f * (1.0f + peak), "%s capture differs from the direct render by %g (peak %g) at %.0f",
          planarLayout ? "planar" : "interleaved", d, peak, rate);
    N60RealtimeAudioBridgeSnapshot s0 = N60RealtimeAudioBridgeGetSnapshot(bridge);
    CHECK(s0.capturedFrames == kTotal && s0.overrunFrames == 0, "captured %llu overrun %llu at %.0f",
          (unsigned long long)s0.capturedFrames, (unsigned long long)s0.overrunFrames, rate);

    /* 2. Overrun. Four 256-frame captures with no output in between: the ring (1000 frames) keeps 1000, drops 24. */
    for (uint32_t b = 0; b < 4u; ++b) {
        fillCapture(&cap, at + b * 256u, 256u);
        atomic_store(&armed, 1);
        N60CaptureIOProc(0, &ts, cap.list, &ts, &outList, &ts, bridge);
        atomic_store(&armed, 0);
    }
    N60RealtimeAudioBridgeSnapshot s1 = N60RealtimeAudioBridgeGetSnapshot(bridge);
    CHECK(s1.overrunFrames - s0.overrunFrames == 24u, "overrun counted %llu, want 24 at %.0f",
          (unsigned long long)(s1.overrunFrames - s0.overrunFrames), rate);
    CHECK(s1.capturedFrames - s0.capturedFrames == kCapacity, "stored %llu, want %u at %.0f",
          (unsigned long long)(s1.capturedFrames - s0.capturedFrames), kCapacity, rate);
    /* Then the reader drains the 1000 kept frames, and capture resumes after the dropped 24. */
    static float drained[kCapacity * 2], resumed[512 * 2];
    for (uint32_t done = 0; done < kCapacity;) {
        const uint32_t n = kCapacity - done < 200u ? kCapacity - done : 200u;
        outList.mBuffers[0].mDataByteSize = (UInt32)(n * 2u * sizeof(float));
        atomic_store(&armed, 1);
        N60OutputIOProc(0, &ts, cap.list, &ts, &outList, &ts, bridge);
        atomic_store(&armed, 0);
        memcpy(drained + (size_t)done * 2u, out, n * 2u * sizeof(float));
        done += n;
    }
    const uint32_t next = at + 1024u;
    for (uint32_t done = 0; done < 512u; done += 128u) {
        fillCapture(&cap, next + done, 128u);
        outList.mBuffers[0].mDataByteSize = 128u * 2u * sizeof(float);
        atomic_store(&armed, 1);
        N60CaptureIOProc(0, &ts, cap.list, &ts, &outList, &ts, bridge);
        N60OutputIOProc(0, &ts, cap.list, &ts, &outList, &ts, bridge);
        atomic_store(&armed, 0);
        memcpy(resumed + (size_t)done * 2u, out, 128u * 2u * sizeof(float));
    }
    /* The reference renderer sees the kept 1000 frames, never the 24 dropped, then the resumed programme. */
    static float wantKept[kCapacity * 2], wantResumed[512 * 2];
    direct(reference, at, kCapacity, wantKept);
    direct(reference, next, 512u, wantResumed);
    CHECK(maxDiff(drained, wantKept, kCapacity * 2u, NULL) <= 1e-6f * (1.0f + peak), "kept frames differ at %.0f", rate);
    CHECK(maxDiff(resumed, wantResumed, 512u * 2u, NULL) <= 1e-6f * (1.0f + peak),
          "audio after the overrun differs (dropped frames rendered late?) at %.0f", rate);

    /* 3. A stereo capture buffer is not a 7.1 programme: refused, nothing written. */
    N60RealtimeAudioBridgeSnapshot s2 = N60RealtimeAudioBridgeGetSnapshot(bridge);
    static float stereo[128 * 2];
    AudioBufferList wrong = {0};
    wrong.mNumberBuffers = 1u;
    wrong.mBuffers[0].mNumberChannels = 2u;
    wrong.mBuffers[0].mDataByteSize = sizeof stereo;
    wrong.mBuffers[0].mData = stereo;
    N60CaptureIOProc(0, &ts, &wrong, &ts, &outList, &ts, bridge);
    N60RealtimeAudioBridgeSnapshot s3 = N60RealtimeAudioBridgeGetSnapshot(bridge);
    CHECK(s3.unsupportedBufferLayouts == s2.unsupportedBufferLayouts + 1u && s3.capturedFrames == s2.capturedFrames,
          "a stereo capture buffer was not refused at %.0f", rate);

    CHECK(atomic_load(&events) == 0, "capture or output callbacks allocated or freed %ld times at %.0f",
          atomic_load(&events), rate);

    N60RealtimeAudioBridgeDestroy(bridge);
    n60_graph_retire(graph);
    n60_xtc_surround_free(viaBridge);
    n60_xtc_surround_free(reference);
    free(p.early);
    free(p.tail);
}

int main(void) {
    malloc_logger = logger;
    for (size_t i = 0; i < sizeof kRates / sizeof kRates[0]; ++i) {
        runCase(kRates[i], false);
        runCase(kRates[i], true);
    }
    malloc_logger = NULL;
    if (failures != 0) {
        fprintf(stderr, "e35_surround_capture: %d failure(s)\n", failures);
        return 1;
    }
    puts("e35_surround_capture: OK (ring wrap, overrun, refused layout, no allocation; 8 rates, interleaved and planar)");
    return 0;
}
