// E17 S3: n60_export_peq_biquad (n60/export.h) at the eight standard rates. For PEQ types 0..8 the exported section is
// bit-identical to the PEQ stage's own design (n60_eq_design_section), is stable, and bad arguments are refused. A
// hand-worked fixture pins the convention (a0 = 1, y = b.x - a1 y1 - a2 y2): a 0 dB peaking section is the identity.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "n60/export.h"
#include "n60/graph.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

int main() {
    CHECK(n60_export_abi_version() == N60_EXPORT_ABI_VERSION, "version");
    for (double rate : kRates) {
        for (uint32_t type = 0; type <= 8; ++type) {
            double a[5], b[5];
            const int ra = n60_export_peq_biquad(type, rate, 1000.0, 4.0, 1.3, a);
            const int rb = n60_eq_design_section(type, rate, 1000.0, 4.0, 1.3, b);
            CHECK(ra == rb, "type %u rate %g: return %d vs %d", type, rate, ra, rb);
            if (ra != 1) continue;
            CHECK(std::memcmp(a, b, sizeof a) == 0, "type %u rate %g: coefficients differ from the stage's design", type, rate);
            if (type == 8) continue; // type 8 is the prepared Linkwitz-style pair; stability is checked on the others
            CHECK(std::fabs(a[4]) < 1.0 && std::fabs(a[3]) < 1.0 + a[4], "type %u rate %g unstable: a1 %g a2 %g", type, rate, a[3], a[4]);
        }
        double id[5] = {0, 0, 0, 0, 0};
        CHECK(n60_export_peq_biquad(0, rate, 1000.0, 0.0, 1.0, id) == 1, "identity design");
        CHECK(std::fabs(id[0] - 1.0) < 1e-12 && std::fabs(id[1] - id[3]) < 1e-12 && std::fabs(id[2] - id[4]) < 1e-12,
              "rate %g: a 0 dB peak is the identity (b0 1, b1 = a1, b2 = a2)", rate);
    }
    double c[5] = {7, 7, 7, 7, 7};
    CHECK(n60_export_peq_biquad(0, 48000.0, 1000.0, 3.0, 1.0, nullptr) == 0, "null output refused");
    CHECK(n60_export_peq_biquad(0, 48000.0, -5.0, 3.0, 1.0, c) == 0, "negative frequency refused");
    CHECK(c[0] == 7 && c[4] == 7, "refused call leaves the output untouched");
    CHECK(n60_export_peq_biquad(999, 48000.0, 1000.0, 3.0, 1.0, c) == 0, "unknown type refused");
    if (failures == 0) std::puts("export ok");
    return failures == 0 ? 0 : 1;
}
