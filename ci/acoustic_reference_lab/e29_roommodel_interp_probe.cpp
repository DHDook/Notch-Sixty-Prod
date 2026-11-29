// E29 S9 (G8): acoustic reference lab, probe half. Runs n60_roommodel_interpolate on three measured neighbours whose
// impulse responses are single impulses (known gain, whole-sample delay), at each standard rate, and prints what the core
// answers. The Python half checks every number against an independent evaluation of the written formula.
// Output: "NB <i> <gain> <delaySamples>", "CASE <rate> <status> <reason> <complexValid> <crossoverHz> <spacingM> <tauQ>",
// "BAND <k> <centreHz> <levelDb> <spreadDb> <confidence> <status>", "BIN <freqHz> <re> <im>", "FAR <status> <reason>".
#include <cmath>
#include <cstdio>
#include <vector>

#include "n60/roommodel.h"

namespace {
const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const double kSource[3] = {0.0, 3.0, 1.2};
const double kPos[3][3] = {{1.0, 1.0, 1.2}, {1.5, 1.0, 1.2}, {1.0, 1.5, 1.2}};
const double kGain[3] = {1.0, 0.8, 1.25};
const double kQuery[3] = {1.2, 1.2, 1.2};
const double kFar[3] = {4.0, 4.0, 1.2};
const double kBinTargetsHz[3] = {40.0, 80.0, 120.0};
double dist(const double *a, const double *b) {
    return std::sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2]));
}
}  // namespace

int main() {
    for (double rate : kRates) {
        uint32_t n = 4096;
        while (n < rate / 2.0) n <<= 1;
        std::vector<std::vector<float>> irs(3, std::vector<float>(8192, 0.0f));
        n60_roommodel_neighbour nb[3];
        for (int i = 0; i < 3; ++i) {
            const long d = std::lround(dist(kSource, kPos[i]) / 343.0 * rate);
            irs[i][static_cast<size_t>(d)] = static_cast<float>(kGain[i]);
            nb[i] = {{kPos[i][0], kPos[i][1], kPos[i][2]}, irs[i].data(), 8192, 1, 0.0};
            std::printf("NB %d %.6f %ld\n", i, kGain[i], d);
        }
        n60_roommodel_query q{};
        q.structSize = sizeof(q);
        q.fftSize = n;
        q.sampleRate = rate;
        for (int k = 0; k < 3; ++k) { q.source[k] = kSource[k]; q.query[k] = kQuery[k]; }
        q.neighbourCount = 3;
        n60_roommodel_result r{};
        r.structSize = sizeof(r);
        std::vector<double> re(n / 2 + 1), im(n / 2 + 1);
        const int status = n60_roommodel_interpolate(&q, nb, &r, re.data(), im.data());
        std::printf("CASE %g %d %d %u %.6f %.6f %.9f\n", rate, status, r.reason, r.complexValid, r.crossoverHz, r.spacingM, r.delaySeconds);
        for (uint32_t k = 0; k < N60_ROOMMODEL_BAND_COUNT; ++k)
            std::printf("BAND %u %.4f %.6f %.6f %.6f %d\n", k, r.bandCentreHz[k], r.levelDb[k], r.spreadDb[k], r.confidence[k], r.bandStatus[k]);
        for (double f : kBinTargetsHz) {
            const size_t b = static_cast<size_t>(std::llround(f / r.binHz));
            std::printf("BIN %.6f %.9f %.9f\n", b * r.binHz, re[b], im[b]);
        }
        n60_roommodel_query far = q;
        for (int k = 0; k < 3; ++k) far.query[k] = kFar[k];
        n60_roommodel_result fr{};
        fr.structSize = sizeof(fr);
        const int fs = n60_roommodel_interpolate(&far, nb, &fr, nullptr, nullptr);
        std::printf("FAR %d %d\n", fs, fr.reason);
    }
    return 0;
}
