// E21 S12 part 8: headphone DSP, binaural runtime, head tracking, loudness capture, speaker driver processing and
// subwoofer tuning, now core C++ (ported bit-identically from the header-only C; the bit-identity run is in the PR text).
// Behavioural checks at the eight standard rates; the old harnesses (validate_pr43/55/56/57/59/66) keep running on macOS.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/binaural_renderer.h"
#include "n60/head_tracked_binaural_runtime.h"
#include "n60/headphone_dsp.h"
#include "n60/loudness_capture.h"
#include "n60/speaker_driver_processing.h"
#include "n60/subwoofer_tuning.h"

// N60_ATOMIC is std::atomic<T> in C++ and _Atomic T in C: the structs shared with the C bridges need equal size and
// alignment members (clang accepts _Atomic(T) in C++ as the C-side spelling).
#if defined(__clang__)
#define N60_SAME_ATOMIC_LAYOUT(T)                                              \
    static_assert(sizeof(N60_ATOMIC(T)) == sizeof(_Atomic(T)), #T " size");    \
    static_assert(alignof(N60_ATOMIC(T)) == alignof(_Atomic(T)), #T " alignment")
N60_SAME_ATOMIC_LAYOUT(uint32_t);
N60_SAME_ATOMIC_LAYOUT(uint64_t);
N60_SAME_ATOMIC_LAYOUT(bool);
#endif
static_assert(std::atomic<uint64_t>::is_always_lock_free, "head pose publication must be lock free");
static_assert(N60_LOUDNESS_CAPTURE_MAX_CAPACITY_FRAMES >= 96000u, "loudness ring covers 0.25 s at 384 kHz");

namespace {
int failures = 0;
#define CHECK(cond)                                                                       \
    do {                                                                                  \
        if (!(cond)) {                                                                    \
            std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
            ++failures;                                                                   \
        }                                                                                 \
    } while (0)

const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

void headphone(double rate) {
    // Unity: passthrough. Gain, polarity and delay land where they should.
    N60HeadphoneDSPSnapshot s = N60HeadphoneDSPSnapshotMakeUnity(rate);
    CHECK(N60HeadphoneDSPSnapshotIsValid(&s));
    N60HeadphoneDSPRuntime *r = N60HeadphoneDSPRuntimeCreate();
    CHECK(r != nullptr && N60HeadphoneDSPRuntimePrepare(r, &s));
    CHECK(N60HeadphoneDSPRuntimeIsPreparedForSnapshot(r, &s));
    float l = 0, rr = 0;
    CHECK(N60HeadphoneDSPProcessStereoFrame(r, &s, 0.25f, -0.5f, &l, &rr));
    CHECK(std::fabs(l - 0.25f) < 1e-6f && std::fabs(rr + 0.5f) < 1e-6f);
    N60HeadphoneDSPRuntimeDestroy(r);

    CHECK(N60HeadphoneDSPSetChannelGain(&s, 0, 0.5f));
    CHECK(N60HeadphoneDSPSetChannelPolarityInverted(&s, 1, true));
    CHECK(N60HeadphoneDSPSetChannelDelayFrames(&s, 1, 40));
    CHECK(!N60HeadphoneDSPSetChannelDelayFrames(&s, 1, N60_HEADPHONE_MAX_DELAY_FRAMES + 1u));
    r = N60HeadphoneDSPRuntimeCreate();
    CHECK(r && N60HeadphoneDSPRuntimePrepare(r, &s));
    int rightAt = -1;
    for (int i = 0; i < 100; ++i) {
        CHECK(N60HeadphoneDSPProcessStereoFrame(r, &s, i == 0 ? 1.0f : 0.0f, i == 0 ? 1.0f : 0.0f, &l, &rr));
        if (i == 0) CHECK(std::fabs(l - 0.5f) < 1e-6f);
        if (std::fabs(rr + 1.0f) < 1e-6f) rightAt = i;
    }
    CHECK(rightAt == 40);
    N60HeadphoneDSPRuntimeDestroy(r);

    // A +6 dB peaking band at 1 kHz: a 1 kHz tone ends up about twice as loud.
    N60HeadphoneDSPSnapshot e = N60HeadphoneDSPSnapshotMakeUnity(rate);
    CHECK(N60HeadphoneDSPSetChannelEQBand(&e, 0, 0, N60BiquadFilterTypePeaking, 1000.0, 6.0, 1.0, true));
    r = N60HeadphoneDSPRuntimeCreate();
    CHECK(r && N60HeadphoneDSPRuntimePrepare(r, &e));
    double peak = 0.0;
    const int n = (int)(rate * 0.2);
    for (int i = 0; i < n; ++i) {
        const float x = (float)std::sin(2.0 * M_PI * 1000.0 * i / rate);
        N60HeadphoneDSPProcessStereoFrame(r, &e, x, x, &l, &rr);
        if (i > n / 2) peak = std::fmax(peak, std::fabs(l));
    }
    CHECK(std::fabs(peak - std::pow(10.0, 6.0 / 20.0)) < 0.03);
    N60HeadphoneDSPRuntimeDestroy(r);

    // Crossfeed bleeds a left-only signal into the right ear; bypassed it does not.
    N60HeadphoneDSPSnapshot x = N60HeadphoneDSPSnapshotMakeUnity(rate);
    CHECK(N60HeadphoneDSPSetCrossfeed(&x, 0.8f, 30.0, 0.0875, 700.0, true));
    r = N60HeadphoneDSPRuntimeCreate();
    CHECK(r && N60HeadphoneDSPRuntimePrepare(r, &x));
    double bleed = 0.0;
    for (int i = 0; i < 2000; ++i) {
        N60HeadphoneDSPProcessStereoFrame(r, &x, 0.5f, 0.0f, &l, &rr);
        bleed = std::fmax(bleed, std::fabs(rr));
    }
    CHECK(bleed > 0.01);
    N60HeadphoneDSPRuntimeDestroy(r);
}

void binaural(double rate) {
    const uint32_t taps = 200u;
    N60ProgramChannelLayout layout = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo);
    N60BinauralProfileDescriptor d = N60BinauralProfileDescriptorMake(rate, layout, N60BinauralProfileKindHRTF, taps);
    CHECK(N60BinauralProfileDescriptorIsValid(&d, N60_BINAURAL_MAX_TAPS));
    // Channel 0 -> left ear delta at tap 3, channel 1 -> right ear delta at tap 5.
    std::vector<float> L(2u * taps, 0.0f), R(2u * taps, 0.0f);
    L[3] = 1.0f;
    R[taps + 5] = 1.0f;
    N60HeadTrackedBinauralRuntime *rt = N60HeadTrackedBinauralRuntimeCreate(d, L.data(), R.data());
    CHECK(rt != nullptr);
    if (!rt) return;
    CHECK(N60HeadTrackedBinauralRuntimeLatencyFrames(rt) == N60_BINAURAL_PARTITION_FRAMES);
    CHECK(N60HeadTrackedBinauralRuntimePoseIsLockFree(rt));
    int leftAt = -1, rightAt = -1;
    for (int i = 0; i < 600; ++i) {
        if (i % 64 == 0) N60HeadTrackedBinauralRuntimeBeginBuffer(rt);
        const float in[2] = {i == 0 ? 1.0f : 0.0f, i == 0 ? 1.0f : 0.0f};
        float l = 0, r = 0;
        CHECK(N60HeadTrackedBinauralRuntimeProcessFrame(rt, in, 2u, &l, &r));
        if (std::fabs(l - 1.0f) < 1e-4f) leftAt = i;
        if (std::fabs(r - 1.0f) < 1e-4f) rightAt = i;
    }
    CHECK(leftAt == (int)N60_BINAURAL_PARTITION_FRAMES + 3);
    CHECK(rightAt == (int)N60_BINAURAL_PARTITION_FRAMES + 5);

    // A new head pose prepares the spare renderer and crossfades to it; counters report it.
    N60HeadPose pose{};
    pose.yawDegrees = 20.0;
    CHECK(N60HeadTrackedBinauralRuntimeCanPrepareGeneration(rt));
    CHECK(N60HeadTrackedBinauralRuntimePrepareGeneration(rt, d, L.data(), R.data(), pose, 128u, 256u));
    for (int i = 0; i < 4000; ++i) {
        if (i % 64 == 0) N60HeadTrackedBinauralRuntimeBeginBuffer(rt);
        const float in[2] = {0.1f, -0.1f};
        float l = 0, r = 0;
        N60HeadTrackedBinauralRuntimeProcessFrame(rt, in, 2u, &l, &r);
    }
    const N60HeadTrackedBinauralSnapshot snap = N60HeadTrackedBinauralRuntimeGetSnapshot(rt);
    CHECK(snap.acceptedGenerations == 1u && snap.completedTransitions == 1u && snap.activeRendererIndex == 1u);
    CHECK(!snap.transitionBusy);
    CHECK(std::fabs(snap.currentPose.yawDegrees - 20.0) < 0.01);
    N60HeadTrackedBinauralRuntimeDestroy(rt);

    // Pose maths: a source straight ahead moves opposite to a head turn.
    N60BinauralProfileDescriptor rel = d;
    CHECK(N60BinauralProfileDescriptorApplyHeadPose(&d, pose, &rel));
    CHECK(std::fabs(rel.sources[0].azimuthDegrees - d.sources[0].azimuthDegrees) > 1.0);
}

void loudness(double rate) {
    N60LoudnessCapture *c = N60LoudnessCaptureCreate(2u, 3u, rate);
    CHECK(c != nullptr);
    if (!c) return;
    CHECK(N60LoudnessCaptureCapacityForRate(rate) >= N60_LOUDNESS_CAPTURE_MIN_CAPACITY_FRAMES);
    CHECK(N60LoudnessCaptureCapacityForRate(rate) >= (uint32_t)(rate * 0.25));
    // No demand: nothing is captured, and (E21 S14 part 3, E28 G32) no planes are held.
    CHECK(N60LoudnessCaptureBeginBlock(c, 100u).frames == 0u);
    CHECK(N60LoudnessCaptureReservedBytes(c) == 0u && c->input == nullptr && c->output == nullptr);
    N60LoudnessCaptureSetDemand(c, true);
    CHECK(N60LoudnessCaptureDemand(c));
    CHECK(N60LoudnessCaptureReservedBytes(c) == (uint64_t)c->capacityFrames * 5u * sizeof(float));
    {
        // The largest ring a bridge can ask for (every program role plus eight sub feeds) holds nothing until demanded,
        // then exactly its own channel counts.
        N60LoudnessCapture *big = N60LoudnessCaptureCreate(
            N60_MAX_PROGRAM_CHANNELS, N60_LOUDNESS_CAPTURE_MAX_OUTPUT_CHANNELS, rate);
        CHECK(big != nullptr);
        if (big) {
            CHECK(N60LoudnessCaptureReservedBytes(big) == 0u);
            N60LoudnessCaptureSetDemand(big, true);
            CHECK(N60LoudnessCaptureReservedBytes(big)
                  == (uint64_t)big->capacityFrames
                         * (N60_MAX_PROGRAM_CHANNELS + N60_LOUDNESS_CAPTURE_MAX_OUTPUT_CHANNELS) * sizeof(float));
            N60LoudnessCaptureDestroy(big);
        }
    }
    N60LoudnessCaptureBlock b = N60LoudnessCaptureBeginBlock(c, 50u);
    CHECK(b.frames == 50u);
    for (uint32_t f = 0; f < b.frames; ++f) {
        const float in[2] = {(float)f, -(float)f};
        const float out[3] = {2.0f * f, 3.0f * f, 4.0f * f};
        N60LoudnessCaptureWriteInput(c, b, f, in);
        N60LoudnessCaptureWriteOutput(c, b, f, out);
    }
    N60LoudnessCaptureCommit(c, b);
    CHECK(N60LoudnessCaptureGetSnapshot(c).availableFrames == 50u);
    std::vector<float> in(100u * 2u), out(100u * 3u);
    CHECK(N60LoudnessCaptureRead(c, in.data(), out.data(), 100u) == 50u);
    CHECK(in[2 * 7] == 7.0f && in[2 * 7 + 1] == -7.0f && out[3 * 9 + 2] == 36.0f);
    // A block larger than the free space is truncated and the shortfall counted.
    const uint32_t cap = c->capacityFrames;
    b = N60LoudnessCaptureBeginBlock(c, cap + 10u);
    CHECK(b.frames < cap + 10u);
    N60LoudnessCaptureCommit(c, b);
    CHECK(N60LoudnessCaptureGetSnapshot(c).droppedFrames > 0u);
    N60LoudnessCaptureDiscard(c);
    CHECK(N60LoudnessCaptureGetSnapshot(c).availableFrames == 0u);
    N60LoudnessCaptureDestroy(c);
}

void driver() {
    N60SpeakerDriverProcessingSnapshot s = N60SpeakerDriverProcessingSnapshotMakeBypassed();
    CHECK(N60SpeakerDriverProcessingSnapshotSetBus(&s, 0u, true, nullptr, 0u, 0.5f, false, 5u, 0.0f, false, 1.0f, 0.99f));
    CHECK(N60SpeakerDriverProcessingSnapshotSetBus(&s, 1u, true, nullptr, 0u, 1.0f, true, 0u, 0.0f, true, 0.25f, 0.99f));
    CHECK(!N60SpeakerDriverProcessingSnapshotSetBus(&s, N60_SPEAKER_DRIVER_BUS_COUNT, true, nullptr, 0u, 1.0f, false, 0u,
                                                    0.0f, false, 1.0f, 0.99f));
    s.valid = true;
    s.enabled = true;
    auto *r = new N60SpeakerDriverProcessingRuntime();
    CHECK(N60SpeakerDriverProcessingRuntimeConfigure(r, s));
    int at = -1;
    for (int i = 0; i < 20; ++i) {
        float v[N60_SPEAKER_DRIVER_BUS_COUNT] = {};
        v[0] = i == 0 ? 1.0f : 0.0f;
        v[1] = 1.0f;  // bus 1: inverted and limited to 0.25
        N60SpeakerDriverProcessingRuntimeProcessValues(r, v);
        if (std::fabs(v[0] - 0.5f) < 1e-6f) at = i;
        CHECK(std::fabs(v[1]) <= 0.25f + 1e-6f && v[1] < 0.0f);
    }
    CHECK(at == 5);
    delete r;
}

void subwoofer(double rate) {
    N60ProgramChannelLayout layout = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutFiveOne);
    N60MultichannelBassManagementSnapshot s = N60MultichannelBassManagementSnapshotMake(rate, layout, 2u);
    CHECK(N60SubwooferOutputSetSubsonicHighPass(&s, 0u, 20.0, 0.7071, true));
    CHECK(N60SubwooferOutputSetPhaseAlignment(&s, 0u, 80.0, 0.7, true));
    CHECK(N60SubwooferOutputSetUserEQBand(&s, 0u, 0u, N60BiquadFilterTypePeaking, 50.0, -3.0, 1.0, true));
    CHECK(!N60SubwooferOutputSetUserEQBand(&s, 0u, N60_SUBWOOFER_USER_EQ_SECTIONS, N60BiquadFilterTypePeaking, 60.0, 1.0,
                                           1.0, true));
    CHECK(!N60SubwooferOutputSetSubsonicHighPass(&s, 0u, 0.0, 0.707, true));
    CHECK(s.subwoofers[0].eqSections[N60_SUBWOOFER_SUBSONIC_SECTION].type == N60BiquadFilterTypeHighPass);
    CHECK(s.subwoofers[0].eqSections[N60_SUBWOOFER_PHASE_ALIGNMENT_SECTION].type == N60BiquadFilterTypeAllPass);
    CHECK(s.subwoofers[0].eqSections[N60_SUBWOOFER_USER_EQ_FIRST_SECTION].enabled);
    CHECK(N60MultichannelBassManagementSnapshotIsValid(&s));
}
}  // namespace

int main() {
    for (double r : kRates) {
        headphone(r);
        binaural(r);
        loudness(r);
        subwoofer(r);
    }
    driver();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("headphone/binaural port tests passed");
    return 0;
}
