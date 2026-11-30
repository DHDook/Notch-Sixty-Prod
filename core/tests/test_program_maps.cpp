// E21 S12 part 6: channel router, downmix compiler, linked-dynamics maps and the legacy denoiser setter, now core C++.
// Behavioural checks with exact expectations (the C harnesses pr38, pr53 and pr59 keep running against the same code).
#include <math.h>
#include <cstdio>

#include "n60/channel_router.h"
#include "n60/downmix.h"
#include "n60/dynamics_legacy_advanced.h"
#include "n60/linked_dynamics.h"

namespace {

int failures = 0;
#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
            ++failures;                                                          \
        }                                                                        \
    } while (0)

void testRouter() {
    const N60ProgramChannelLayout stereo = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo);
    N60ChannelRoutingMatrix identity;
    CHECK(N60ChannelRoutingMatrixCompileSemanticReorder(&stereo, &stereo, &identity));
    CHECK(N60ChannelRoutingMatrixIsIdentity(&identity));

    const N60ChannelRoute routes[] = {{0, 0, 0.5f}, {1, 0, 0.5f}};
    N60ChannelRoutingMatrix mono;
    CHECK(N60ChannelRoutingMatrixCompile(2, 1, routes, 2, &mono));
    const float in[2] = {1.0f, 0.5f};
    float out[1] = {};
    CHECK(N60ChannelRoutingMatrixProcessFrame(&mono, in, out) && out[0] == 0.75f);

    const N60ChannelRoute duplicate[] = {{0, 0, 1.0f}, {0, 0, 1.0f}};
    N60ChannelRoutingMatrix rejected;
    CHECK(!N60ChannelRoutingMatrixCompile(2, 2, duplicate, 2, &rejected));
    const N60ChannelRoute nonFinite[] = {{0, 0, NAN}};
    CHECK(!N60ChannelRoutingMatrixCompile(2, 2, nonFinite, 1, &rejected));
    const N60ChannelRoute outOfRange[] = {{2, 0, 1.0f}};
    CHECK(!N60ChannelRoutingMatrixCompile(2, 2, outOfRange, 1, &rejected));
}

void testDownmix() {
    const N60ProgramChannelLayout fiveOne = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutFiveOne);
    const N60ProgramChannelLayout stereo = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo);
    N60DownmixPlan drop, fold;
    CHECK(N60DownmixCompile(fiveOne, stereo, N60DownmixLFEDrop, &drop));
    CHECK(!drop.lfeFolded);
    CHECK(N60DownmixCompile(fiveOne, stereo, N60DownmixLFEFoldToFronts, &fold));
    CHECK(fold.lfeFolded);
    // An LFE-only frame reaches both fronts at 0.5 only when folded.
    const int32_t lfe = N60ProgramChannelLayoutIndexOfRole(&fiveOne, N60ProgramChannelRoleLowFrequencyEffects);
    CHECK(lfe >= 0);
    float frame[N60_MAX_PROGRAM_CHANNELS] = {};
    frame[lfe] = 1.0f;
    float out[2] = {};
    CHECK(N60ChannelRoutingMatrixProcessFrame(&drop.matrix, frame, out) && out[0] == 0.0f && out[1] == 0.0f);
    CHECK(N60ChannelRoutingMatrixProcessFrame(&fold.matrix, frame, out) && out[0] == 0.5f && out[1] == 0.5f);
    CHECK(fold.recommendedPreampDB <= 0.0f);
    N60DownmixPlan none;
    CHECK(!N60DownmixCompile(fiveOne, stereo, (N60DownmixLFEPolicy)7, &none));
}

void testLinkedDynamics() {
    const N60ProgramChannelLayout fiveOne = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutFiveOne);
    N60LinkedDynamicsLinkMap map;
    CHECK(N60LinkedDynamicsLinkMapMakeSemanticDefaults(fiveOne, &map));
    CHECK(map.groupCount == 4u);  // front pair, centre, LFE, rear or side pair
    float frame[N60_MAX_PROGRAM_CHANNELS] = {};
    const int32_t left = N60ProgramChannelLayoutIndexOfRole(&fiveOne, N60ProgramChannelRoleFrontLeft);
    const int32_t right = N60ProgramChannelLayoutIndexOfRole(&fiveOne, N60ProgramChannelRoleFrontRight);
    frame[left] = 0.25f;
    frame[right] = -0.75f;
    float detectors[N60_LINKED_DYNAMICS_MAX_GROUPS] = {};
    CHECK(N60LinkedDynamicsMeasureFrame(&map, frame, detectors));
    const int group = map.groupForChannel[left];
    CHECK(group >= 0 && group == map.groupForChannel[right] && detectors[group] == 0.75f);
    float gains[N60_LINKED_DYNAMICS_MAX_GROUPS];
    for (float &g : gains) g = 1.0f;
    gains[group] = 0.5f;
    float output[N60_MAX_PROGRAM_CHANNELS] = {};
    CHECK(N60LinkedDynamicsApplyGroupGains(&map, frame, gains, output));
    CHECK(output[left] == 0.125f && output[right] == -0.375f);
    gains[group] = 5.0f;
    CHECK(!N60LinkedDynamicsApplyGroupGains(&map, frame, gains, output));
}

void testLegacyDenoiserAtStandardRates() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        N60DynamicsSnapshot snapshot = N60DynamicsSnapshotMakeBypassed(rate);
        const bool ok = N60DynamicsSnapshotSetSpectralDenoiserLegacyAdvanced(
            &snapshot, rate, true, N60DenoiserTuningStandard, N60DenoiserQualityHigh, 0.5f, -60.0f, false, 0.0f, 150.0f, 0u,
            N60DenoiserProfileCommandNone, true, 0.01f, 11.0f, 21.0f);
        CHECK(ok);
        if (!ok) continue;
        const double frameMs = ((double)snapshot.spectralDenoiser.hopSize / rate) * 1000.0;
        CHECK(fabsf(snapshot.spectralDenoiser.minimumGain - 0.01f) < 1e-7f);
        CHECK(fabsf(snapshot.spectralDenoiser.suppressionRelease - (float)exp(-frameMs / 11.0)) < 1e-6f);
        CHECK(fabsf(snapshot.spectralDenoiser.suppressionAttack - (float)exp(-frameMs / 21.0)) < 1e-6f);
        N60DynamicsSnapshot bad = N60DynamicsSnapshotMakeBypassed(rate);
        CHECK(!N60DynamicsSnapshotSetSpectralDenoiserLegacyAdvanced(
            &bad, rate, true, N60DenoiserTuningStandard, N60DenoiserQualityHigh, 0.5f, -60.0f, false, 0.0f, 150.0f, 0u,
            N60DenoiserProfileCommandNone, true, 0.9f, 11.0f, 21.0f));  // minimum gain above 0.5 is rejected
    }
}

}  // namespace

int main() {
    testRouter();
    testDownmix();
    testLinkedDynamics();
    testLegacyDenoiserAtStandardRates();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("program maps tests passed");
    return 0;
}
