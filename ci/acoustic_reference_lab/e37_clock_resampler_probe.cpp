// E37 S1 reference-lab probe: a tone through one clock-follower resampler at each standard rate and ratio offset. Prints one
// row per case: rate, ppm, tone Hz, output amplitude, fitted output frequency in cycles per sample, residual dB, and the
// nearest-neighbour reference error dB. The oracle (e37_clock_resampler_reference.py) knows only the written model.
#include <cstdio>

#include "clock_measure.hpp"

using namespace clockmeasure;

int main() {
    for (double rate : kRates) {
        for (double ppm : {-300.0, 0.0, 120.0}) {
            for (double frac : {0.02, 0.45, 0.9}) {
                const double f = frac * rate / 2.0;
                const ToneRun t = toneRun(rate, f, ppm, 8000);
                if (!t.ok) return 1;
                const double cps = f / rate * (1.0 + ppm * 1e-6);
                const Fit fit = fitTone(t.out, cps);
                std::printf("case %.0f %.1f %.3f %.8f %.3f %.12f\n", rate, ppm, frac, fit.amplitude, fit.residualDb, cps);
            }
        }
    }
    return 0;
}
