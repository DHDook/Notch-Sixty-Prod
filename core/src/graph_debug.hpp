// Test-only view of the graph host (E9 S2). Not part of the C ABI: the tests link libn60core and include this.
#ifndef N60_CORE_GRAPH_DEBUG_HPP
#define N60_CORE_GRAPH_DEBUG_HPP

#include <cstdint>

#include "n60/graph.h"

// Most bytes of bulk clearing and carry copying any one n60_graph_process call has done since build.
extern "C" uint64_t n60_graph_debug_peak_rt_bytes(const n60_graph *graph);

// G123: most shed-ring bytes any one callback has copied (adopt and render step), NOT capped by the allowance, so the up-to-4 KiB
// progress minimum of the render step is visible (n60_graph_debug_peak_rt_bytes is capped by it).
extern "C" uint64_t n60_graph_debug_peak_ring_copy_bytes(const n60_graph *graph);

// E23 S5f: settling stages the idle path has rendered in full (not by their control step) since the graph was built.
extern "C" uint64_t n60_graph_debug_idle_full_renders(const n60_graph *graph);

// The bulk byte allowance of one callback of `frames` frames (S2b: 1 KiB per frame, 4 KiB to 256 KiB).
extern "C" uint64_t n60_graph_debug_rt_budget(uint32_t frames);
// G68: bytes the small stage-state carries (shed rings included) copied at the last adopt. Read between process calls only.
extern "C" uint64_t n60_graph_debug_small_carry_bytes(const n60_graph *graph);
// E23 S5e: exact-zero frames after which the live snapshot has no control state left to settle (the wait before S5e).
// Read between process calls only.
extern "C" uint32_t n60_graph_debug_idle_settle_frames(const n60_graph *graph);
// Lazy FIR carries given up because a parameter upstream of the filter was posted during the copy window.
extern "C" uint32_t n60_graph_debug_carry_abandoned(const n60_graph *graph);

// E23 S7a: from the next block, the load window (and so the late-block count) measures every n60_graph_process call as
// `ratio` x its block period instead of reading the clock (ratio <= 0 goes back to the clock). Defined only when graph.cpp is
// built with -DN60_GRAPH_PROFILE, like the profile hooks (n60/profile.h); product builds do not have it.
extern "C" void n60_graph_debug_set_render_cost(n60_graph *graph, double ratio);
// E38 S50: `hook` runs on the rendering thread at the moment a retired graph can be collected, with 1 when the readers can still
// find that graph as the live one (never right). Set between process calls. Same builds only.
extern "C" void n60_graph_debug_set_retired_hook(n60_graph *graph, void (*hook)(void *context, uint32_t stillLive), void *context);

#endif
