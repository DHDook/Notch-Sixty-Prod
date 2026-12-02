/* E23 K2b: the denoiser and protection disabled paths. The kernel dynamics, individual-parking and dynamic-EQ checks that lived
 * here tested the deleted N60Dynamics / N60DynamicEQ processing; core/tests/test_disabled_neutral.c holds the graph equivalent. */
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#include "n60/protection.h"
#include "n60/spectral_denoiser.h"

static int validate_denoiser(double sampleRate) {
    N60SpectralDenoiserRuntime *runtime = N60SpectralDenoiserCreate();
    if (runtime == NULL) {
        fprintf(stderr, "failed to create denoiser runtime at %.0f Hz\n", sampleRate);
        return 1;
    }

    N60SpectralDenoiserSnapshot snapshot = N60SpectralDenoiserSnapshotMakeBypassed(sampleRate);
    const uint32_t frameCount = snapshot.fftSize * 4u;
    for (uint32_t frame = 0; frame < frameCount; ++frame) {
        float leftIn = 0.31f * sinf((float)frame * 0.017f);
        float rightIn = 0.23f * cosf((float)frame * 0.013f);
        float leftOut = 0.0f;
        float rightOut = 0.0f;
        N60SpectralDenoiserProcessStereoFrameValidated(
            runtime,
            &snapshot,
            sampleRate,
            leftIn,
            rightIn,
            &leftOut,
            &rightOut
        );
        if (leftOut != leftIn || rightOut != rightIn) {
            fprintf(stderr, "disabled denoiser changed audio at %.0f Hz frame %u\n", sampleRate, frame);
            N60SpectralDenoiserDestroy(runtime);
            return 1;
        }
    }

    N60SpectralDenoiserTelemetry telemetry = N60SpectralDenoiserRuntimeTelemetry(runtime);
    if (telemetry.spectralFramesProcessed != 0u) {
        fprintf(stderr,
                "disabled denoiser ran spectral work at %.0f Hz: %llu frames\n",
                sampleRate,
                (unsigned long long)telemetry.spectralFramesProcessed);
        N60SpectralDenoiserDestroy(runtime);
        return 1;
    }

    N60SpectralDenoiserDestroy(runtime);
    return 0;
}

static int validate_protection(double sampleRate) {
    N60ProtectionRuntime *runtime = N60ProtectionRuntimeCreate();
    if (runtime == NULL) {
        fprintf(stderr, "failed to create protection runtime at %.0f Hz\n", sampleRate);
        return 1;
    }
    N60ProtectionSnapshot snapshot = N60ProtectionSnapshotMakeBypassed(sampleRate);
    if (snapshot.effectiveFactor != N60OversamplingFactor1x
        || snapshot.softClipperEnabled
        || snapshot.limiterEnabled) {
        fprintf(stderr, "protection bypass snapshot is not neutral at %.0f Hz\n", sampleRate);
        N60ProtectionRuntimeDestroy(runtime);
        return 1;
    }

    N60ProtectionRuntimeBeginBuffer(runtime);
    for (uint32_t frame = 0; frame < 20000u; ++frame) {
        float leftIn = 0.33f * sinf((float)frame * 0.014f);
        float rightIn = -0.29f * cosf((float)frame * 0.010f);
        float left = leftIn;
        float right = rightIn;
        N60ProtectionProcessStereoFrame(runtime, &snapshot, &left, &right);
        if (left != leftIn || right != rightIn) {
            fprintf(stderr, "neutral protection changed audio at %.0f Hz frame %u\n", sampleRate, frame);
            N60ProtectionRuntimeDestroy(runtime);
            return 1;
        }
    }

    N60ProtectionTelemetry telemetry = N60ProtectionRuntimeTelemetry(runtime);
    if (telemetry.inputTruePeakLinear != 0.0f
        || telemetry.outputTruePeakLinear != 0.0f
        || telemetry.limiterGainReductionDB != 0.0f
        || telemetry.limiterSafetyClampSamples != 0u
        || telemetry.gainRiderAttenuationDB != 0.0f
        || telemetry.sustainedLimiterGainReductionDB != 0.0f
        || telemetry.truePeakGuardActive) {
        fprintf(stderr, "neutral protection performed hidden analysis at %.0f Hz\n", sampleRate);
        N60ProtectionRuntimeDestroy(runtime);
        return 1;
    }

    N60ProtectionRuntimeDestroy(runtime);
    return 0;
}

int main(void) {
    static const double sampleRates[] = {44100.0, 48000.0, 96000.0, 192000.0, 384000.0};
    for (uint32_t index = 0; index < sizeof(sampleRates) / sizeof(sampleRates[0]); ++index) {
        if (validate_denoiser(sampleRates[index]) != 0) return 1;
        if (validate_protection(sampleRates[index]) != 0) return 1;
    }

    puts("PR35 disabled-DSP fast-path validation passed");
    return 0;
}
