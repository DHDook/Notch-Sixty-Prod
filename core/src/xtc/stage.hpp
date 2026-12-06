// E35 S2 (graph ABI v58): the CROSSTALK stage, a two-in two-out FIR crosstalk canceller on a lane pair.
//
// Parameters (see CROSSTALK in n60/graph.h): [0] T taps per filter (1..32768), [1] m modelling delay in frames (0..T-1),
// [2] strength 0..1 (live, ramped), [3] declared headroom dB (0..60, read by the host's headroom model only), then 4 T taps
// in the order speaker A from input A, A from B, B from A, B from B (n60_xtc_design_model's order, A = left).
//
// Output: y = d + s (c - d), where c is the 2x2 convolution of the input pair with the four filters and d is the input delayed
// by 256 + m frames, so s = 0 is a pure delay (bit-exact) and s = 1 is the canceller alone. The strength ramps over the
// snapshot's ramp window. Filters change only by a new snapshot (the graph's silent warm and crossfade is the swap).
//
// Realtime documentation (AGENTS.md section 4):
//  - allocation: none. The real-FFT plan, the four filter spectra, the two input spectrum rings, the overlap buffers, the
//    scratch and the dry delay rings are stage-shared state in the snapshot arena, laid out and filled at build.
//  - synchronisation: none; the state is the realtime thread's once the snapshot is published.
//  - latency: 256 + m frames (one partition of 256 frames plus the design's modelling delay), on both lanes.
//  - work: whole-buffer, in runs that end at partition edges. Per 256 frames: two forward and two inverse real FFTs of 512
//    points and 4 ceil(T / 256) spectrum multiply-accumulates of 257 bins (uniformly partitioned overlap-save). The
//    multiply-accumulates of the older partitions are spread over the partition's callbacks (E35 S3, G7): each callback
//    does the share due at its fill, all done by frame 224, so the callback that completes a partition does only the four
//    transforms and the newest partition's four products (fully so at callbacks of 32 frames or fewer; at larger callbacks
//    it also does the share due by its last frame). The output is the same for any block sizes.
//  - sample rate: any; T comes from the designer (40 ms rounded up to a power of two: 2048 at 44.1 / 48 kHz, 16384 at
//    352.8 / 384 kHz). Nothing in the stage depends on the rate.
//  - channels: exactly two lanes (laneA, laneB).
//  - reset: a fresh snapshot starts with zero history and the strength at its target. n60_graph_invalidate_history drops the
//    history in O(1) (counters plus about 10 KiB of overlap buffers and accumulators); stale spectra and dry samples are never read.
//  - bypass: strength 0 and a shed stage are both the input delayed by exactly 256 + m frames, bit for bit, so the latency
//    never changes.
//  - non-finite input: a NaN or infinity reaches both outputs and stays in the spectrum ring for up to T + 256 frames (the
//    stage does not scrub its input; a history reset clears it at once); denormals are flushed by the graph's FP environment.
#ifndef N60_CORE_XTC_STAGE_HPP
#define N60_CORE_XTC_STAGE_HPP

#include <cstddef>
#include <cstdint>

#include "../snapshot.hpp"
#include "../platform/rt.hpp"

namespace n60::xtc {

constexpr uint32_t kFixedParams = 4;

// Control thread. 4 + 4 T when [0] is a valid tap count, else 0.
uint32_t paramCount(const float *p, uint32_t have);
// Control thread and live-post check. Range of parameter i (p[0] already valid).
bool paramOk(uint32_t i, float v, const float *p) N60_RT_NONBLOCKING;
// Control thread. Bytes of stage-shared state for a validated parameter list.
size_t sharedBytes(const float *p);
// Control thread, at build (arena zeroed). Plans the FFT and transforms the filters.
void init(SnapHeader *h, const StageRec &r);
// Realtime thread. Runs the canceller in place on lanes a and b.
void run(SnapHeader *h, StageRec &r, float *a, float *b, uint32_t frames) N60_RT_NONBLOCKING;
// Frames of latency (256 + m).
uint32_t latency(const float *p) N60_RT_NONBLOCKING;
// Frames of input history the output depends on (T + 256): the silent warm of a new or changed stage.
uint32_t historyFrames(const float *p) N60_RT_NONBLOCKING;
// Frames until the output is silent after the input goes silent (history, latency and the partition edge).
uint32_t tailFrames(const float *p) N60_RT_NONBLOCKING;

}  // namespace n60::xtc

#endif
