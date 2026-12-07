// E37 S4a: the satellite's private hooks into the resampler for the anchored delay (N60_CLOCK_SATELLITE_ANCHORED). Not part
// of the C interface. Threads as noted per function; none allocates, locks or makes a system call.
#ifndef N60_CLOCK_RESAMPLER_INTERNAL_HPP
#define N60_CLOCK_RESAMPLER_INTERNAL_HPP

#include <cstdint>

#include "n60/clock.h"
#include "../platform/rt.hpp"

namespace n60::clockinternal {

// Producer (master) thread: the ring's write index in lane frames (frames pushed and accepted since reset).
uint64_t resamplerWriteIndex(const n60_clock_resampler *r) N60_RT_NONBLOCKING;
// Control plane, at create: anchored mode. In anchored mode a prime happens only at a finite anchor, unless the caller
// allows the v3 placement for that pull (after a bounded run of blocks with no usable host time).
void resamplerSetAnchoredMode(n60_clock_resampler *r, bool anchored);
// Consumer (satellite) thread, before a pull: where the read head should be, in absolute lane frames, at the first output
// frame of that pull. A finite value makes the next prime (if the resampler is unprimed) place the head there (advanced
// by the applied step for a prime later in the block) instead of `targetFillFrames` behind the write index, and waits
// silently while the ring does not hold the frames that position needs. NaN: no anchor this pull; outside anchored mode,
// or with `allowFallback`, the v3 prime; in anchored mode without it, the resampler stays unprimed (silent) this pull.
void resamplerSetAnchor(n60_clock_resampler *r, double lanePosition, bool allowFallback = false) N60_RT_NONBLOCKING;
// Control thread, normally while the producer and consumer are stopped (E37 G30; a clear while running is allowed and
// at worst mis-gates one callback's count): drops before the next pull are start-up fill
// again, not overruns. The satellite's relock calls it, so a stop and start that keeps the satellite counts like a new one.
void resamplerRearmStartupGate(n60_clock_resampler *r);
// Consumer thread: 1 while primed.
bool resamplerPrimed(const n60_clock_resampler *r) N60_RT_NONBLOCKING;
// Consumer thread: the read head in absolute lane frames (the bit-exact copy's index while bypass is fully engaged).
double resamplerReadPosition(const n60_clock_resampler *r) N60_RT_NONBLOCKING;

}  // namespace n60::clockinternal

#endif
