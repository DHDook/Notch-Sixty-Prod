/* E23 K2b: the dynamic-EQ snapshot setters (N60DynamicEQ.c, configuration half): every shape configures, a boost-only notch is
 * refused. The processing checks (dual-mono and mid/side isolation) moved to core/tests/test_dsp.c with the kernel. */
#include "n60/dynamic_eq.h"

#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static void require_true(bool condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        exit(1);
    }
}

static bool configure_band(
    N60DynamicEQSnapshot *snapshot,
    double sampleRate,
    N60DynamicEQLane lane,
    uint32_t index,
    N60DynamicEQShape shape,
    N60DynamicEQDirection direction,
    double frequencyHz
) {
    return N60DynamicEQSnapshotSetBandForLane(
        snapshot,
        sampleRate,
        lane,
        index,
        true,
        shape,
        frequencyHz,
        1.0f,
        0.0f,
        -36.0f,
        10.0f,
        -18.0f,
        2.0f,
        50.0f,
        direction,
        -50.0f,
        2.0f,
        6.0f,
        N60DynamicEQDetectorPeak,
        25.0f
    );
}

static void validate_shapes(double sampleRate) {
    const N60DynamicEQShape shapes[] = {
        N60DynamicEQShapePeak,
        N60DynamicEQShapeLowShelf,
        N60DynamicEQShapeHighShelf,
        N60DynamicEQShapeNotch,
        N60DynamicEQShapeBandPass,
        N60DynamicEQShapeTilt,
    };
    const size_t shapeCount = sizeof(shapes) / sizeof(shapes[0]);
    N60DynamicEQSnapshot snapshot = N60DynamicEQSnapshotMakeBypassed(sampleRate);
    require_true(N60DynamicEQSnapshotSetDomain(&snapshot, N60DynamicEQDomainLinkedStereo), "set linked domain");
    require_true(N60DynamicEQSnapshotSetEnabled(&snapshot, true), "enable linked dynamic EQ");

    for (size_t i = 0; i < shapeCount; ++i) {
        N60DynamicEQDirection direction = shapes[i] == N60DynamicEQShapeNotch
            ? N60DynamicEQDirectionCutOnly : N60DynamicEQDirectionBoth;
        double frequency = 1000.0 + 250.0 * (double)i;
        require_true(
            configure_band(&snapshot, sampleRate, N60DynamicEQLanePrimary, (uint32_t)i, shapes[i], direction, frequency),
            "configure supported dynamic shape"
        );
    }
    require_true(N60DynamicEQSnapshotIsValid(snapshot), "supported-shape snapshot valid");

    N60DynamicEQSnapshot invalidNotch = N60DynamicEQSnapshotMakeBypassed(sampleRate);
    require_true(
        !configure_band(
            &invalidNotch,
            sampleRate,
            N60DynamicEQLanePrimary,
            0,
            N60DynamicEQShapeNotch,
            N60DynamicEQDirectionBoostOnly,
            2000.0
        ),
        "notch boost-only rejected"
    );
}

int main(void) {
    const double rates[] = {44100.0, 48000.0, 96000.0, 192000.0, 384000.0};
    const size_t rateCount = sizeof(rates) / sizeof(rates[0]);
    for (size_t i = 0; i < rateCount; ++i) {
        validate_shapes(rates[i]);
        printf("PASS dynamic-EQ snapshot validation at %.0f Hz\n", rates[i]);
    }
    return 0;
}
