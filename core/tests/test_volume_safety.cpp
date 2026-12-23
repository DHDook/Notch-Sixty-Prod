// E30 S5: the volume limit and the headroom rules for a contour that follows a volume applied after the graph. The headroom
// is checked against the LOUDNESS stage itself at the eight standard rates: a low tone at the reserved level never leaves
// the graph louder than it came in.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <vector>

#include "n60/graph.h"
#include "n60/measure.h"

namespace {
int failures = 0;
void check(bool ok, const char *what, double at = 0) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.6g\n", what, at); ++failures; }
}

// Gain in dB of the settled LOUDNESS stage for a 30 Hz tone (well under its 120 Hz low band), its own master gain param as
// given and no OUTPUT_GAIN.
double contourGainDb(double rate, float levelSource, float masterParam, float strength, float maxBoost, double toneDb) {
    // Match and dialogue leveler are off, at values their range checks accept.
    std::vector<float> p = {0, 0, -16, 6, 1, 3, 1, strength, 1, levelSource, 83, maxBoost, 0, masterParam, 0, 0, 300, 3000,
                            6, 2, 6, 100, 100, 500, -50, 2.5f, 8, 10, 500, 0.3f, 0.7f, 0.5f};
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_LOUDNESS;
    s.stageId = 1;
    s.laneB = 1;
    s.params = p.data();
    s.paramCount = (uint32_t)p.size();
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 4096;
    d.inputChannels = d.outputChannels = 2;
    d.stages = &s;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    const n60_status st = n60_graph_build(&d, &g);
    if (st != N60_STATUS_OK) { std::fprintf(stderr, "loudness build %d\n", (int)st); return NAN; }
    std::vector<float> l(4096), r(4096), ol(4096), orr(4096);
    const float *in[2] = {l.data(), r.data()};
    float *out[2] = {ol.data(), orr.data()};
    const double amp = std::pow(10.0, toneDb / 20.0), w = 2 * 3.14159265358979323846 * 30.0 / rate;
    const size_t total = (size_t)(4 * rate), tail = (size_t)(3 * rate);
    double peak = 0;
    for (size_t n = 0; n < total; n += 4096) {
        for (size_t i = 0; i < 4096; ++i) l[i] = r[i] = (float)(amp * std::sin(w * (double)(n + i)));
        n60_graph_process(g, in, out, 4096);
        if (n > tail) for (float v : ol) peak = std::max(peak, (double)std::fabs(v));
    }
    n60_graph_retire(g);
    return 20 * std::log10(peak / amp);
}
}  // namespace

int main() {
    const double inf = std::numeric_limits<double>::infinity(), nan = std::numeric_limits<double>::quiet_NaN();

    // The limit: never above it, never above the asked level, idempotent, and quiet on bad input.
    for (double limit : {0.0, -1.0, -6.0, -20.0, -40.0, -60.0, 12.0})
        for (double level = 0; level <= 1.0; level += 0.01) {
            const double out = n60_measure_volume_limit_level(level, limit);
            check(out <= level && out >= 0, "limit never raises", level);
            check(out == 0 || 20 * std::log10(n60_measure_volume_taper_gain(out)) <= std::min(limit, 0.0) + 1e-9, "limit holds", limit);
            check(n60_measure_volume_limit_level(out, limit) == out, "limit is idempotent", level);
            if (20 * std::log10(n60_measure_volume_taper_gain(level)) < limit - 1e-9) check(out == level, "below the limit is untouched", level);
        }
    check(n60_measure_volume_limit_level(1.0, 0.0) == 1.0, "0 dB limit is full level");
    check(n60_measure_volume_limit_level(5.0, 0.0) == 1.0, "level clamps to 1");
    check(n60_measure_volume_limit_level(nan, -6) == 0 && n60_measure_volume_limit_level(inf, -6) == 0
              && n60_measure_volume_limit_level(1, nan) == 0 && n60_measure_volume_limit_level(1, -inf) == 0,
          "bad input is quiet");
    check(n60_measure_volume_limit_level(1, inf) == 1, "no limit");

    // The contour's gain.
    check(std::fabs(n60_measure_volume_contour_gain(0.5, -20) - 0.05) < 1e-15, "gain product");
    check(n60_measure_volume_contour_gain(0.5, 6) == 0.5, "a volume above 0 dB counts as 0");
    check(n60_measure_volume_contour_gain(1, -inf) == 0, "muted volume");
    check(std::isnan(n60_measure_volume_contour_gain(1.1, 0)) && std::isnan(n60_measure_volume_contour_gain(1, nan))
              && std::isnan(n60_measure_volume_contour_gain(1, inf)), "bad gain input");

    // Headroom: none without a later volume, whatever the settings.
    for (double strength : {0.0, 0.5, 1.0})
        for (double master : {1.0, 0.5, 0.1, 0.001, 0.0}) {
            check(n60_measure_system_contour_headroom_db(0, master, strength, 20) == 0, "software volume needs none", master);
            check(n60_measure_system_contour_headroom_db(6, master, strength, 20) == 0, "later volume above 0 dB", master);
        }
    check(std::fabs(n60_measure_system_contour_headroom_db(-46, 1, 1, 20) - 10) < 1e-6, "0.25 dB per dB below -6 dB");
    check(std::fabs(n60_measure_system_contour_headroom_db(-46, 1, 0.5, 20) - 5) < 1e-6, "strength scales it");
    check(n60_measure_system_contour_headroom_db(-inf, 1, 1, 12) == 12, "capped at the maximum boost");
    check(std::fabs(n60_measure_system_contour_headroom_db(-40, 0.5011872336272722, 1, 20) - 4) < 1e-6, "master gain attenuates it");
    check(n60_measure_integrated_contour_headroom_db(1, 1, 12) == 12
              && n60_measure_integrated_contour_headroom_db(1, 0.25, 12) == 3
              && n60_measure_integrated_contour_headroom_db(0.1, 1, 12) == 0
              && n60_measure_integrated_contour_headroom_db(0, 1, 12) == 0, "integrated reserve");
    check(std::isnan(n60_measure_system_contour_headroom_db(nan, 1, 1, 12)) && std::isnan(n60_measure_system_contour_headroom_db(inf, 1, 1, 12))
              && std::isnan(n60_measure_system_contour_headroom_db(-6, 2, 1, 12)) && std::isnan(n60_measure_integrated_contour_headroom_db(1, 2, 12))
              && std::isnan(n60_measure_integrated_contour_headroom_db(-1, 1, 12)) && std::isnan(n60_measure_integrated_contour_headroom_db(1, 1, -1)),
          "bad headroom input");

    // Against the stage: the reserve is at least the stage's own boost, and close to it for System Volume.
    for (double rate : {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0}) {
        const double later = -36, reserve = n60_measure_system_contour_headroom_db(later, 1, 1, 20);
        const double gain = contourGainDb(rate, 0, (float)n60_measure_volume_contour_gain(1, later), 1, 20, -reserve);
        check(gain > 5 && gain <= reserve + 0.05 && gain > reserve - 1.0, "system volume boost fits its reserve", rate);
        const double quiet = contourGainDb(rate, 1, 1, 1, 12, -50);
        check(quiet > 6 && quiet <= n60_measure_integrated_contour_headroom_db(1, 1, 12) + 0.05, "integrated boost fits its reserve", rate);
        check(std::fabs(contourGainDb(rate, 0, 1, 1, 20, -20)) < 0.05, "no contour at full volume", rate);
    }
    if (failures == 0) std::puts("volume safety: ok");
    return failures == 0 ? 0 : 1;
}
