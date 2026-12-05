// E35 S1 reference-lab probe: designs the model-mode crosstalk canceller (speakers at +-30 degrees, 2 m, default
// beta and strength) through the production header at the eight standard rates and prints the filters for the
// independent oracle in e35_xtc_reference.py.
#include "n60/xtc.h"

#include <cstdio>
#include <vector>

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double fs : rates) {
        n60_xtc_options o;
        n60_xtc_geometry g;
        if (n60_xtc_defaults(fs, &o) != N60_XTC_OK) return 2;
        if (n60_xtc_geometry_symmetric(30.0, 2.0, &g) != N60_XTC_OK) return 3;
        std::vector<float> f(4u * o.tap_count);
        n60_xtc_info info;
        info.struct_size = sizeof info;
        if (n60_xtc_design_model(&o, &g, f.data(), f.size(), &info) != N60_XTC_OK) return 4;
        std::printf("RATE %.0f %u %u %.17g %.17g %.17g %.17g\n", fs, o.tap_count, info.latency_frames, info.regularisation,
                    info.plant_scale, info.predicted_separation_db, info.headroom_db);
        for (uint32_t i = 0; i < o.tap_count; ++i) {
            std::printf("%.9g %.9g %.9g %.9g\n", f[i], f[o.tap_count + i], f[2u * o.tap_count + i], f[3u * o.tap_count + i]);
        }
    }
    return 0;
}
