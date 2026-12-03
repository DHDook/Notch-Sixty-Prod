// PR85 / E21 G66b: the macOS SOFA bridge (N60SOFABridge.c) reads a user-selected file and decodes it with the core reader.
// Behaviour checks on the generated fixtures (core/tests/fixtures/sofa, path in N60_SOFA_FIXTURE_DIR): the path and the buffer entry
// points agree, positions and impulse responses are correct (including Type=spherical to Cartesian), and bad input is rejected.
#include "N60SOFABridge.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef N60_SOFA_FIXTURE_DIR
#define N60_SOFA_FIXTURE_DIR "core/tests/fixtures/sofa"
#endif

static int failures = 0;
#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
            ++failures;                                                          \
        }                                                                        \
    } while (0)

static unsigned char *readAll(const char *path, size_t *size) {
    FILE *f = fopen(path, "rb");
    if (f == NULL) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *bytes = (unsigned char *)malloc((size_t)n);
    if (bytes != NULL && fread(bytes, 1, (size_t)n, f) != (size_t)n) {
        free(bytes);
        bytes = NULL;
    }
    fclose(f);
    *size = (size_t)n;
    return bytes;
}

static void checkFixture(const char *name, int spherical) {
    char path[512];
    snprintf(path, sizeof path, "%s/%s", N60_SOFA_FIXTURE_DIR, name);
    N60SOFAStatus status = N60SOFAStatusParseFailed;
    N60SOFADocument *fromPath = N60SOFADocumentOpen(path, &status);
    CHECK(fromPath != NULL && status == N60SOFAStatusOK);
    size_t size = 0;
    unsigned char *bytes = readAll(path, &size);
    CHECK(bytes != NULL);
    N60SOFADocument *fromBuffer = bytes != NULL ? N60SOFADocumentOpenBuffer(bytes, size, &status) : NULL;
    CHECK(fromBuffer != NULL);
    if (fromPath == NULL || fromBuffer == NULL) {
        N60SOFADocumentDestroy(fromPath);
        N60SOFADocumentDestroy(fromBuffer);
        free(bytes);
        return;
    }
    N60SOFAMetadata a = {0}, b = {0};
    CHECK(N60SOFADocumentGetMetadata(fromPath, &a) && N60SOFADocumentGetMetadata(fromBuffer, &b));
    CHECK(a.measurementCount == 5u && a.receiverCount == 2u && a.emitterCount == 1u && a.tapCount == 96u);
    CHECK(a.sampleRate == 48000.0 && !a.emitterDependent);
    CHECK(a.measurementCount == b.measurementCount && a.tapCount == b.tapCount && a.sampleRate == b.sampleRate);
    const char *conventions = N60SOFADocumentGetAttribute(fromPath, "SOFAConventions");
    CHECK(conventions != NULL && strcmp(conventions, "SimpleFreeFieldHRIR") == 0);

    const double pi = 3.14159265358979323846;
    for (uint32_t m = 0; m < a.measurementCount; ++m) {
        double p[3], q[3];
        CHECK(N60SOFADocumentCopySourcePosition(fromPath, m, p) && N60SOFADocumentCopySourcePosition(fromBuffer, m, q));
        CHECK(p[0] == q[0] && p[1] == q[1] && p[2] == q[2]);
        if (spherical) {
            const double az = 30.0 * m * pi / 180.0, el = (10.0 * m - 20.0) * pi / 180.0, r = 1.25 + 0.1 * m;
            CHECK(fabs(p[0] - r * cos(el) * cos(az)) < 1e-5 && fabs(p[1] - r * cos(el) * sin(az)) < 1e-5 &&
                  fabs(p[2] - r * sin(el)) < 1e-5);
        } else {
            CHECK(p[2] == 1.25);
        }
        float taps[96], other[96];
        for (uint32_t r = 0; r < a.receiverCount; ++r) {
            CHECK(N60SOFADocumentCopyImpulseResponse(fromPath, m, r, 0, taps, 96));
            CHECK(N60SOFADocumentCopyImpulseResponse(fromBuffer, m, r, 0, other, 96));
            CHECK(memcmp(taps, other, sizeof taps) == 0);
        }
    }
    N60SOFADocumentDestroy(fromPath);
    N60SOFADocumentDestroy(fromBuffer);
    free(bytes);
}

int main(void) {
    const char *description = N60SOFAStatusDescription(N60SOFAStatusUnsupportedDataType);
    CHECK(description != NULL && strstr(description, "FIR") != NULL);

    checkFixture("simple_hrir_contig.sofa", 0);
    checkFixture("simple_hrir_chunked.sofa", 0);
    checkFixture("simple_hrir_spherical.sofa", 1);

    N60SOFAStatus status = N60SOFAStatusOK;
    const void *volatile none = NULL;  // opaque NULL: the API is annotated nonnull
    CHECK(N60SOFADocumentOpen((const char *)none, &status) == NULL && status == N60SOFAStatusInvalidArgument);
    CHECK(N60SOFADocumentOpen("", &status) == NULL && status == N60SOFAStatusInvalidArgument);
    CHECK(N60SOFADocumentOpen("/nonexistent/hrtf.sofa", &status) == NULL && status == N60SOFAStatusParseFailed);
    CHECK(N60SOFADocumentOpenBuffer(none, 10, &status) == NULL && status == N60SOFAStatusInvalidArgument);
    CHECK(N60SOFADocumentOpenBuffer("x", 0, &status) == NULL && status == N60SOFAStatusInvalidArgument);
    CHECK(N60SOFADocumentOpenBuffer("not an hdf5 file at all", 23, &status) == NULL && status == N60SOFAStatusParseFailed);

    // A file cut short must be rejected cleanly, never crash.
    char path[512];
    snprintf(path, sizeof path, "%s/simple_hrir_chunked.sofa", N60_SOFA_FIXTURE_DIR);
    size_t size = 0;
    unsigned char *bytes = readAll(path, &size);
    CHECK(bytes != NULL);
    if (bytes != NULL) {
        CHECK(N60SOFADocumentOpenBuffer(bytes, size / 2u, &status) == NULL && status != N60SOFAStatusOK);
        free(bytes);
    }

    if (failures != 0) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    puts("PR85 native SOFA bridge passed");
    return 0;
}
