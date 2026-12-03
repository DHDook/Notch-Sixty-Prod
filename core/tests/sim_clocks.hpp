// E37 S2: a simulated device clock for the multi-DAC tests (shared by S2 to S6). A device that runs at
// nominalRate x (1 + ppm x 1e-6) and delivers a block of `frames` every frames / actualRate seconds of virtual host time.
#ifndef N60_TESTS_SIM_CLOCKS_HPP
#define N60_TESTS_SIM_CLOCKS_HPP

#include <cstdint>

namespace n60 {

class SimClock {
public:
    SimClock(double nominalRate, double ppm, double startSeconds) : nominal_(nominalRate), rate_(nominalRate * (1.0 + ppm * 1e-6)), t_(startSeconds) {}
    double time() const { return t_; }
    void advance(uint32_t frames) { t_ += static_cast<double>(frames) / rate_; }
    void setPpm(double ppm) { rate_ = nominal_ * (1.0 + ppm * 1e-6); }

private:
    double nominal_, rate_, t_;
};

}  // namespace n60

#endif
