// Internal entry points of the joint bass optimiser shared with the crossover suggestion (E38 S11).
//
// Offline only: control or worker thread, allocates freely, never called from an audio callback.
#ifndef N60_CORRECT_BASS_INTERNAL_HPP
#define N60_CORRECT_BASS_INTERNAL_HPP

#include <complex>
#include <cstdint>
#include <vector>

#include "n60/correct.h"
#include "n60/xover.h"

namespace n60::correct {

// One branch of an analogue prototype split at fc, evaluated at s = j hz / fc (high-pass: the s -> 1/s image). The
// joint optimiser uses it for every non-LR4 crossover and the multi-way suggestion for every boundary.
std::complex<double> prototypeResponse(const n60_xover_prototype &proto, bool highPass, double hz, double fc);

// The optimiser's own checks of the problem and parameters, without designing: OK, ERR_TIMING or ERR_ARGUMENT.
int32_t bassValidate(const n60_correct_problem *problem, const n60_correct_bass_params *params);

// Every (channel, seat) IR of the problem on the correction grid (channel-major, N60_CORRECT_GRID_POINTS complex
// values each), exactly as n60_correct_bass_optimise computes them for `irSeconds`. False on allocation or size failure.
bool bassSpectra(const n60_correct_problem *problem, double irSeconds, std::vector<std::vector<std::complex<double>>> &out);

// n60_correct_bass_optimise with the grid spectra supplied (NULL: computed from the IRs). The spectra must come from
// bassSpectra with params->ir_seconds; the result is then bit-identical to the public call.
int32_t bassOptimise(const n60_correct_problem *problem, const n60_correct_bass_params *params,
                     const std::vector<std::vector<std::complex<double>>> *spectra, n60_correct_design_grid *grids,
                     n60_correct_bass_report *report, double *before_db, double *after_db);

}  // namespace n60::correct

#endif
