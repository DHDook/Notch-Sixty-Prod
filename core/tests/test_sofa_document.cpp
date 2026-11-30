// E21 S12 part 6: behaviour of the portable SOFA document (validation, indexing, fallbacks, ownership) on synthetic decoded
// arrays. No HDF5 file is needed: the container decode is the macOS backend; this covers everything after it.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include <vector>

#include "n60/sofa.h"

namespace {

int failures = 0;
#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
            ++failures;                                                          \
        }                                                                        \
    } while (0)

struct Fixture {
    uint32_t M = 3, R = 2, E = 1, N = 4;
    const char *dataType = "FIR";
    const char *irDims = "MRN";
    std::vector<float> ir, rate, source, delay;
    int released = 0;
    N60SOFAInput input{};

    explicit Fixture(double sampleRate = 48000.0) {
        ir.resize((size_t)M * R * N);
        for (size_t i = 0; i < ir.size(); ++i) ir[i] = (float)i * 0.01f;
        rate = {(float)sampleRate};
        source.resize((size_t)M * 3);
        for (size_t i = 0; i < source.size(); ++i) source[i] = (float)i;
        rebuild();
    }

    static const char *attribute(void *context, const char *name) {
        Fixture *self = static_cast<Fixture *>(context);
        return strcmp(name, "DataType") == 0 ? self->dataType : nullptr;
    }
    static void release(void *context) { ++static_cast<Fixture *>(context)->released; }

    void rebuild() {
        input = {};
        input.dimM = M; input.dimR = R; input.dimE = E; input.dimN = N; input.dimI = 1; input.dimC = 3;
        input.dataIR = {ir.data(), ir.size(), irDims};
        input.dataSamplingRate = {rate.data(), rate.size(), rate.size() > 1 ? "M" : "I"};
        input.sourcePosition = {source.data(), source.size(), "MC"};
        if (!delay.empty()) input.dataDelay = {delay.data(), delay.size(), "MRE"};
        input.attribute = &Fixture::attribute;
        input.release = &Fixture::release;
        input.context = this;
    }
};

N60SOFAStatus create(Fixture &f, N60SOFADocument **out) {
    f.rebuild();
    N60SOFAStatus status = N60SOFAStatusOK;
    *out = N60SOFADocumentCreate(&f.input, &status);
    return status;
}

void testValidDocumentAtStandardRates() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        Fixture f(rate);
        N60SOFADocument *doc = nullptr;
        CHECK(create(f, &doc) == N60SOFAStatusOK);
        CHECK(doc != nullptr);
        if (doc == nullptr) continue;
        N60SOFAMetadata meta{};
        CHECK(N60SOFADocumentGetMetadata(doc, &meta));
        CHECK(meta.sampleRate == rate && meta.measurementCount == 3 && meta.receiverCount == 2 && meta.tapCount == 4);
        CHECK(!meta.emitterDependent);

        float ir[4] = {};
        CHECK(N60SOFADocumentCopyImpulseResponse(doc, 2, 1, 0, ir, 4));
        // index = (m * R + r) * N + n
        CHECK(ir[0] == f.ir[(2 * 2 + 1) * 4 + 0] && ir[3] == f.ir[(2 * 2 + 1) * 4 + 3]);
        CHECK(!N60SOFADocumentCopyImpulseResponse(doc, 2, 1, 0, ir, 3));  // capacity too small
        CHECK(!N60SOFADocumentCopyImpulseResponse(doc, 3, 0, 0, ir, 4));  // measurement out of range
        CHECK(!N60SOFADocumentCopyImpulseResponse(doc, 0, 0, 1, ir, 4));  // emitter 1 (also out of range, E == 1)

        double xyz[3] = {};
        CHECK(N60SOFADocumentCopySourcePosition(doc, 1, xyz) && xyz[0] == 3.0 && xyz[1] == 4.0 && xyz[2] == 5.0);
        CHECK(N60SOFADocumentCopyListenerView(doc, 0, xyz) && xyz[0] == 1.0 && xyz[1] == 0.0 && xyz[2] == 0.0);  // fallback
        CHECK(N60SOFADocumentCopyListenerUp(doc, 0, xyz) && xyz[2] == 1.0);
        CHECK(N60SOFADocumentCopyListenerPosition(doc, 0, xyz) && xyz[0] == 0.0);
        CHECK(!N60SOFADocumentCopyReceiverPosition(doc, 0, 0, xyz));  // absent with no fallback
        double delay = 7.0;
        CHECK(N60SOFADocumentGetDelaySamples(doc, 0, 0, 0, &delay) && delay == 0.0);  // absent delay is zero
        CHECK(N60SOFADocumentGetAttribute(doc, "DataType") != nullptr);
        CHECK(N60SOFADocumentGetAttribute(doc, "Missing") == nullptr);

        N60SOFADocumentDestroy(doc);
        CHECK(f.released == 1);
    }
}

void testRejections() {
    N60SOFADocument *doc = nullptr;
    {
        Fixture f;
        f.dataType = "SOS";
        CHECK(create(f, &doc) == N60SOFAStatusUnsupportedDataType && doc == nullptr && f.released == 0);
    }
    {
        Fixture f;
        f.rebuild();
        f.input.dimI = 2;
        N60SOFAStatus status = N60SOFAStatusOK;
        CHECK(N60SOFADocumentCreate(&f.input, &status) == nullptr && status == N60SOFAStatusInvalidDimensions);
    }
    {
        Fixture f;
        f.ir.pop_back();
        CHECK(create(f, &doc) == N60SOFAStatusInvalidArrayShape);
    }
    {
        Fixture f;
        f.ir[5] = NAN;
        CHECK(create(f, &doc) == N60SOFAStatusNonFiniteData);
    }
    {
        Fixture f;
        f.rate = {0.0f};
        CHECK(create(f, &doc) == N60SOFAStatusInvalidSamplingRate);
    }
    {
        Fixture f;
        f.rate = {48000.0f, 48000.0f, 44100.0f};
        CHECK(create(f, &doc) == N60SOFAStatusInconsistentSamplingRate);
    }
    {
        Fixture f;
        f.rate = {96000.0f, 96000.0f, 96000.0f};
        CHECK(create(f, &doc) == N60SOFAStatusOK && doc != nullptr);
        N60SOFADocumentDestroy(doc);
    }
    {
        Fixture f;
        f.R = 33;
        f.ir.assign((size_t)f.M * f.R * f.N, 0.0f);
        CHECK(create(f, &doc) == N60SOFAStatusResourceLimit);
    }
    {
        Fixture f;
        f.delay = {1.0f, INFINITY, 0.0f, 0.0f, 0.0f, 0.0f};
        CHECK(create(f, &doc) == N60SOFAStatusNonFiniteData);
    }
    {
        N60SOFAStatus status = N60SOFAStatusOK;
        CHECK(N60SOFADocumentCreate(nullptr, &status) == nullptr && status == N60SOFAStatusInvalidArgument);
    }
    CHECK(strstr(N60SOFAStatusDescription(N60SOFAStatusUnsupportedDataType), "FIR") != nullptr);
}

void testEmitterDependent() {
    Fixture f;
    f.E = 2;
    f.dataType = "FIR-E";
    f.irDims = "MREN";
    f.ir.resize((size_t)f.M * f.R * f.E * f.N);
    for (size_t i = 0; i < f.ir.size(); ++i) f.ir[i] = (float)i;
    f.delay.assign((size_t)f.M * f.R * f.E, 2.5f);
    N60SOFADocument *doc = nullptr;
    CHECK(create(f, &doc) == N60SOFAStatusOK);
    if (doc == nullptr) return;
    N60SOFAMetadata meta{};
    N60SOFADocumentGetMetadata(doc, &meta);
    CHECK(meta.emitterDependent && meta.emitterCount == 2);
    float ir[4] = {};
    CHECK(N60SOFADocumentCopyImpulseResponse(doc, 1, 1, 1, ir, 4));
    CHECK(ir[0] == (float)(((1 * 2 + 1) * 2 + 1) * 4));
    double delay = 0.0;
    CHECK(N60SOFADocumentGetDelaySamples(doc, 2, 1, 1, &delay) && delay == 2.5);
    N60SOFADocumentDestroy(doc);
}

}  // namespace

int main() {
    testValidDocumentAtStandardRates();
    testRejections();
    testEmitterDependent();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("sofa document tests passed");
    return 0;
}
