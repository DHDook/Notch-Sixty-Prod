/*
 * libn60core export domain (E17 S3). Offline design entries for filter exports (miniDSP biquad files). Pure C, no
 * platform header. Control plane only; nothing here runs on a realtime thread.
 *
 * Realtime documentation (docs/REALTIME_RULES.md): not reachable from process. No allocation, no locks, no state;
 * deterministic; valid at every sample rate to 384 kHz; mono (one section per call).
 */
#ifndef N60_EXPORT_H
#define N60_EXPORT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_EXPORT_ABI_VERSION 1u

uint32_t n60_export_abi_version(void);

/* One PEQ section (graph PEQ types 0..8 and the matched types, see n60_eq_design_section) designed at `sampleRate`.
 * Writes b0, b1, b2, a1, a2 (a0 = 1) in the graph's convention y[n] = b0 x[n] + b1 x[n-1] + b2 x[n-2] - a1 y[n-1]
 * - a2 y[n-2], bit-identical to what the PEQ stage runs at the same rate (it calls the same design). Returns 1, or 0
 * for an argument the stage refuses (coefficients5 is then untouched). A target that wants the opposite sign of a1
 * and a2 flips them itself; this entry never does. */
int32_t n60_export_peq_biquad(uint32_t type, double sampleRate, double hz, double gainDb, double q, double *coefficients5);

#ifdef __cplusplus
}
#endif

#endif /* N60_EXPORT_H */
