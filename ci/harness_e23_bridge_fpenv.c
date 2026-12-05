/* E23 K2 leftovers (E20 G9): the stereo output callback runs with subnormal flush-to-zero through the core's scope
 * (n60_host_fp_enter / n60_host_fp_leave), not a hand-set register in the bridge, and leaves the caller's
 * floating-point mode as it found it. Behavioural, at the eight standard rates:
 *  - a programme sample whose gained value is normal passes through exactly (the path is live);
 *  - a programme sample whose gained value (2e-38 x 0.5 = 1e-38) is subnormal comes out as exact zero: the host gain
 *    runs outside n60_graph_process's own guard, so only the callback scope can flush it;
 *  - the caller's control word is unchanged after every callback, with flush-to-zero off and on in the caller.
 * Built with -Werror=function-effects (ci/harnesses/legacy.sh), so both IOProcs are checked as nonblocking. */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "N60RealtimeAudioBridge.h"
#include "bridge_graph_attach.h"
#include "n60/host.h"

#define MAXB 256u
static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

/* Test-side view of the flush bit, so the harness can put the caller in either mode. */
#if defined(__aarch64__)
static uint64_t fpRead(void) { uint64_t v; __asm__ __volatile__("mrs %0, fpcr" : "=r"(v)); return v; }
static void fpWrite(uint64_t v) { __asm__ __volatile__("msr fpcr, %0" : : "r"(v)); }
static const uint64_t kFlush = 1ull << 24;
#define FP_SUPPORTED 1
#elif defined(__x86_64__)
#include <xmmintrin.h>
static uint64_t fpRead(void) { return _mm_getcsr(); }
static void fpWrite(uint64_t v) { _mm_setcsr((unsigned)v); }
static const uint64_t kFlush = (1ull << 15) | (1ull << 6);
#define FP_SUPPORTED 1
#else
#define FP_SUPPORTED 0
#endif

#if FP_SUPPORTED
static float in[MAXB * 2u], out[MAXB * 2u];

/* Runs `blocks` capture and output callbacks with every input sample `value`; returns the output of the last one.
 * Checks the caller's control word survives each output callback. */
static void run(N60RealtimeAudioBridge *bridge, float value, int blocks, double rate) {
    for (uint32_t i = 0; i < MAXB * 2u; ++i) in[i] = value;
    AudioBufferList inList = {0}, outList = {0};
    inList.mNumberBuffers = outList.mNumberBuffers = 1;
    inList.mBuffers[0].mNumberChannels = outList.mBuffers[0].mNumberChannels = 2;
    inList.mBuffers[0].mDataByteSize = outList.mBuffers[0].mDataByteSize = sizeof in;
    inList.mBuffers[0].mData = in;
    outList.mBuffers[0].mData = out;
    AudioTimeStamp ts = {0};
    for (int b = 0; b < blocks; ++b) {
        N60CaptureIOProc(0, &ts, &inList, &ts, &outList, &ts, bridge);
        const uint64_t before = fpRead();
        N60OutputIOProc(0, &ts, &inList, &ts, &outList, &ts, bridge);
        const uint64_t after = fpRead();
        CHECK(before == after, "caller mode 0x%llx changed to 0x%llx at %.0f",
              (unsigned long long)before, (unsigned long long)after, rate);
    }
}

static void rateCase(double rate, bool callerFlushes) {
    N60RealtimeAudioBridge *bridge = N60RealtimeAudioBridgeCreate(MAXB * 16u);
    CHECK(bridge != NULL, "bridge");
    if (bridge == NULL) return;
    CHECK(n60AttachUnityGraph(bridge, rate, MAXB) != NULL, "attach at %.0f", rate);
    N60RealtimeAudioBridgeConfigureOutputGate(bridge, 0u, 0u);
    N60RealtimeAudioBridgeSetOutputGain(bridge, 0.5f);

    const uint64_t caller = fpRead();
    fpWrite(callerFlushes ? (caller | kFlush) : (caller & ~kFlush));

    /* Live path: 4e-38 x 0.5 = 2e-38 is normal and passes exactly. */
    run(bridge, 4e-38f, 4, rate);
    for (uint32_t i = 0; i < MAXB * 2u; ++i) {
        if (out[i] != 2e-38f) { CHECK(false, "normal sample %u = %g at %.0f", i, (double)out[i], rate); break; }
    }
    /* Subnormal product: flushed to exact zero inside the callback. */
    run(bridge, 2e-38f, 4, rate);
    for (uint32_t i = 0; i < MAXB * 2u; ++i) {
        if (out[i] != 0.0f) { CHECK(false, "subnormal sample %u = %g at %.0f", i, (double)out[i], rate); break; }
    }
    if (!callerFlushes) {
        /* Control: the caller's own mode keeps subnormals, so the zero above came from the callback's scope. */
        volatile float a = 2e-38f, g = 0.5f;
        CHECK(a * g != 0.0f, "caller mode flushes; the check above proves nothing at %.0f", rate);
    }
    fpWrite(caller);
    N60RealtimeAudioBridgeDestroy(bridge);
}

/* The core scope itself: sets the flush bits, returns the caller's word, and restores it exactly. */
static void scopeCase(void) {
    const uint64_t caller = fpRead();
    fpWrite(caller & ~kFlush);
    const uint64_t off = fpRead();
    const uint64_t saved = n60_host_fp_enter();
    CHECK(saved == off, "enter returns the caller's word");
    CHECK((fpRead() & kFlush) == kFlush, "enter sets the flush bits");
    volatile float a = 2e-38f, g = 0.5f;
    CHECK(a * g == 0.0f, "a subnormal product flushes inside the scope");
    n60_host_fp_leave(saved);
    CHECK(fpRead() == off, "leave restores the word");
    fpWrite(caller | kFlush);
    const uint64_t on = fpRead();
    n60_host_fp_leave(n60_host_fp_enter());
    CHECK(fpRead() == on, "a caller already flushing is left flushing");
    fpWrite(caller);
}
#endif

int main(void) {
#if FP_SUPPORTED
    scopeCase();
    for (size_t r = 0; r < sizeof kRates / sizeof kRates[0]; ++r) {
        rateCase(kRates[r], false);
        rateCase(kRates[r], true);
    }
#else
    fprintf(stderr, "e23_bridge_fpenv: no flush mode on this architecture, skipped\n");
#endif
    if (failures != 0) {
        fprintf(stderr, "e23_bridge_fpenv: %d failure(s)\n", failures);
        return 1;
    }
    printf("e23_bridge_fpenv: ok\n");
    return 0;
}
