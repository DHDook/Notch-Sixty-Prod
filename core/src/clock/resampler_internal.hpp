// E37 S4a: the satellite's private hooks into the resampler for the anchored delay (N60_CLOCK_SATELLITE_ANCHORED). Not part
// of the C interface. Threads as noted per function; none allocates, locks or makes a system call.
#ifndef N60_CLOCK_RESAMPLER_INTERNAL_HPP
#define N60_CLOCK_RESAMPLER_INTERNAL_HPP

#include <cstdint>

#include "n60/clock.h"

namespace n60::clockinternal {

// Producer (master) thread: the ring's write index in lane frames (frames pushed and accepted since reset).
uint64_t resamplerWriteIndex(const n60_clock_resampler *r);
// Consumer (satellite) thread, before a pull: where the read head should be, in absolute lane frames, at the first output
// frame of that pull. A finite value makes the next prime (if the resampler is unprimed) place the head there (advanced
// by the applied step for a prime later in the block) instead of `targetFillFrames` behind the write index, and waits
// silently while the ring does not hold the frames that position needs. NaN restores the v3 prime.
void resamplerSetAnchor(n60_clock_resampler *r, double lanePosition);
// Consumer thread: 1 while primed.
bool resamplerPrimed(const n60_clock_resampler *r);
// Consumer thread: the read head in absolute lane frames (the bit-exact copy's index while bypass is fully engaged).
double resamplerReadPosition(const n60_clock_resampler *r);

}  // namespace n60::clockinternal

#endif
