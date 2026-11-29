// E17 S3: export domain (n60/export.h). Wraps the PEQ stage's own section design so exported coefficients are the live ones.
#include "n60/export.h"

#include "n60/graph.h"

extern "C" uint32_t n60_export_abi_version(void) { return N60_EXPORT_ABI_VERSION; }

extern "C" int32_t n60_export_peq_biquad(uint32_t type, double sampleRate, double hz, double gainDb, double q, double *coefficients5) {
    if (coefficients5 == nullptr) return 0;
    return n60_eq_design_section(type, sampleRate, hz, gainDb, q, coefficients5);
}
