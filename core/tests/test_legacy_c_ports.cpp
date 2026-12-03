// E21 S12 part 9: the MIMO FIR runtime and the feed-forward deadline bridge and preview FIR, now core C++, at the eight
// standard rates. The FIR kernel is rate independent (checked once per rate for completeness); the deadline bridge
// carries the sample rate in its timing maths, so it is exercised at every rate. The design-maths headers are covered
// by the ci/validate_pr58/59/73/74 and e8 harnesses, which link this library.
#include <cmath>
#include <cstdio>
#include <vector>

#include "n60/ff_deadline_bridge.h"
#include "n60/ff_preview_fir.h"
#include "n60/mimo_fir_runtime.h"

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate) {
    if (!ok) {
        std::printf("FAIL %s at %.1f Hz\n", what, rate);
        ++failures;
    }
}

void firRuntime(double rate) {
    // Two channels: out0 = 0.5 * in1 delayed 3 frames, out1 = in0. Taps are [output][input][tap].
    const uint32_t channels = 2u, taps = 8u;
    std::vector<float> k(static_cast<size_t>(channels) * channels * taps, 0.0f);
    k[N60MIMOFIRTapOffset(channels, taps, 0u, 1u, 3u)] = 0.5f;
    k[N60MIMOFIRTapOffset(channels, taps, 1u, 0u, 0u)] = 1.0f;
    N60MIMOFIRProgram *program = N60MIMOFIRProgramCreate(channels, k.data(), taps, 0u);
    check(program != nullptr, "program create", rate);
    if (!program) return;
    N60MIMOFIRRuntime *runtime = N60MIMOFIRRuntimeCreate(program);
    check(runtime != nullptr, "runtime create", rate);
    if (!runtime) { N60MIMOFIRProgramDestroy(program); return; }
    // The runtime has a one-partition (256 frame) latency.
    float in[2], out[2];
    for (uint32_t f = 0; f < 600u; ++f) {
        in[0] = f == 0u ? 1.0f : 0.0f;
        in[1] = f == 0u ? 1.0f : 0.0f;
        check(N60MIMOFIRRuntimeProcessFrame(runtime, in, out), "process", rate);
        const float e0 = f == 256u + 3u ? 0.5f : 0.0f;
        const float e1 = f == 256u ? 1.0f : 0.0f;
        check(std::fabs(out[0] - e0) < 1e-5f && std::fabs(out[1] - e1) < 1e-5f, "fir impulse placement", rate);
    }
    N60MIMOFIRRuntimeDestroy(runtime);
    N60MIMOFIRProgramDestroy(program);
}

void deadlineBridge(double rate) {
    N60FFDeadlinePlan plan{};
    plan.routeLeaseToken = 7;
    plan.synchronizedClockToken = 9;
    plan.sampleRate = rate;
    plan.conservativeNoiseLeadSeconds = 0.030;
    plan.referenceAcquisitionSeconds = 0.004;
    plan.processingSeconds = 0.004;
    plan.commandToSeatSeconds = 0.004;
    plan.totalSafetyGuardSeconds = 0.004;
    const float taps[2] = {0.01f, 0.0f};
    N60FeedForwardDeadlineBridge *b = N60FFDeadlineBridgeCreate(256u, &plan, taps, taps, 2u);
    check(b != nullptr, "bridge create", rate);
    if (!b) return;
    N60FFDeadlineOutputWitness w{};
    w.routeLeaseToken = 7;
    w.synchronizedClockToken = 9;
    w.sampleRate = rate;
    w.firstFrame = 0.0;
    w.firstFrameHostSeconds = 1.0;
    w.witnessedAtSeconds = 1.0;
    uint32_t accepted = 0;
    for (uint32_t i = 0; i < 100u; ++i) {
        N60FFDeadlineReference r{};
        r.referenceFrame = static_cast<double>(i);
        r.acousticAtHostSeconds = 1.0 + i / rate;
        r.availableAtHostSeconds = r.acousticAtHostSeconds + 0.002;
        r.evaluatedAtHostSeconds = r.availableAtHostSeconds + 0.0001;
        w.witnessedAtSeconds = r.evaluatedAtHostSeconds;
        w.firstFrameHostSeconds = r.evaluatedAtHostSeconds;
        w.firstFrame = std::floor((r.evaluatedAtHostSeconds - 1.0) * rate);
        if (N60FFDeadlineBridgeProcess(b, &r, &w)) ++accepted;
    }
    N60FFDeadlineSnapshot s = N60FFDeadlineBridgeGetSnapshot(b);
    check(accepted == 100u && s.acceptedRecords == 100u && !s.halted && s.firstFault == N60FFDeadlineFaultNone,
          "accepted records", rate);
    check(!s.outputConnected && !s.liveANCQualified, "never connected", rate);
    std::vector<N60FFDeadlineRecord> rec(128);
    check(N60FFDeadlineBridgeRead(b, rec.data(), 128u) == 100u, "read records", rate);
    // A bad reference halts permanently and discards the queue.
    N60FFDeadlineReference bad{};
    bad.referenceSample = 2.0f;
    check(!N60FFDeadlineBridgeProcess(b, &bad, &w), "bad reference rejected", rate);
    s = N60FFDeadlineBridgeGetSnapshot(b);
    check(s.halted && s.firstFault != N60FFDeadlineFaultNone && s.queuedRecords == 0u, "halt on fault", rate);
    N60FFDeadlineBridgeDestroy(b);
}

void previewFir(double rate) {
    N60FeedForwardPreviewFIR *p = N60FeedForwardPreviewFIRCreate();
    check(p != nullptr, "preview create", rate);
    if (!p) return;
    const float left[2] = {0.01f, 0.005f}, right[2] = {-0.01f, 0.0f};
    check(N60FeedForwardPreviewFIRConfigure(p, left, right, 2u), "preview configure", rate);
    float l = 0, r = 0;
    N60FeedForwardPreviewFIRProcessFrame(p, 1.0f, &l, &r);
    check(std::fabs(l - 0.01f) < 1e-7f && std::fabs(r + 0.01f) < 1e-7f, "preview first tap", rate);
    N60FeedForwardPreviewFIRProcessFrame(p, 0.0f, &l, &r);
    check(std::fabs(l - 0.005f) < 1e-7f && std::fabs(r) < 1e-7f, "preview second tap", rate);
    const float loud[1] = {1.0f};
    check(!N60FeedForwardPreviewFIRConfigure(p, loud, loud, 1u), "loud taps refused", rate);
    N60FeedForwardPreviewFIRSnapshot s = N60FeedForwardPreviewFIRGetSnapshot(p);
    check(s.configured && s.renderedFrames == 2u, "preview snapshot", rate);
    N60FeedForwardPreviewFIRDestroy(p);
}
}  // namespace

int main() {
    const double rates[] = {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0};
    for (double rate : rates) {
        firRuntime(rate);
        deadlineBridge(rate);
        previewFir(rate);
    }
    if (failures == 0) std::printf("legacy C ports (MIMO FIR, feed-forward deadline and preview) OK at 8 rates\n");
    return failures == 0 ? 0 : 1;
}
