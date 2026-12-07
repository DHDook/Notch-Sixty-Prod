// E14 S2 (graph ABI v60): the UPMIX stage, the correlation-mask stereo upmix (upmix.hpp) on the lanes of a wider layout, with
// the multichannel pass-through. Parameters and behaviour: see N60_STAGE_UPMIX in n60/graph.h and docs/epics/E14.md (S2).
//
// Realtime documentation (AGENTS.md section 4):
//  - allocation: none. The engine object, its arena (FFT plan, windows, rings, decorrelator buffers), the per-lane delay rings
//    of the pass-through and the run scratch are stage-shared state in the snapshot arena, laid out and planned at build.
//  - synchronisation: none on the audio path; the readback fields are relaxed atomics written by the realtime thread and read
//    by n60_graph_read_upmix on the control thread.
//  - latency: one STFT frame, n60_upmix_latency_frames(rate) (1024 at 44.1 / 48 kHz up to 8192 at 352.8 / 384 kHz), on
//    every mask lane in every state (upmixing, passing through or crossfading).
//  - work: whole-buffer, in runs of at most 256 frames. Each run scans the non-front lanes, moves every lane through its delay
//    ring, runs the engine in place and mixes. The engine's frame (two forward and five inverse real FFTs of n points, the
//    per-bin mask and the overlap-add) runs in the callback that completes each hop of n / 4 frames (G5: see E14 Gaps).
//  - sample rate: 8 to 768 kHz; the frame scales with the rate so the time and frequency resolution are the same at every rate.
//  - channels: the mask lanes, 2 to 32, with exactly one front left and one front right role.
//  - reset: a fresh snapshot starts from silence, upmixing, with the engine's 0.3 s strength warm-up (covered by the rebuild's
//    silent warm, historyFrames). n60_graph_invalidate_history restarts the engine and clears the delay rings (O(n) per lane,
//    bounded at build); the pass-through state is kept.
//  - idle render (E23 S5, E14 S4 G8): class Keep. The stage runs on the zero lanes while the graph idles, so its frame grid,
//    statistics, strength ramp and pass-through counters advance exactly as in a graph that never idles; a skip would shift
//    the STFT grid, and the mask is not shift-invariant. Its idle tail (idleTail) makes entry wait until its output is
//    exact zero; an all-zero frame skips the transforms, so idling costs the delay rings, the detector and the decorrelators.
//  - non-finite input: the engine reads it as 0; the delay rings pass it through unchanged (the graph's sanitiser follows).
#ifndef N60_CORE_UPMIX_STAGE_HPP
#define N60_CORE_UPMIX_STAGE_HPP

#include <cstddef>
#include <cstdint>

#include "../snapshot.hpp"
#include "../platform/rt.hpp"

namespace n60::upmixstage {

constexpr uint32_t kFixedParams = 2;   // strength, seed
constexpr uint32_t kRunFrames = 256;   // detection and mixing run length

// Control thread. 2 + popcount(laneMask).
uint32_t paramCount(uint64_t laneMask);
// Control thread and live-post check. Range of parameter i.
bool paramOk(uint32_t i, float v) N60_RT_NONBLOCKING;
// Control thread. Whole-stage check (roles make a valid engine layout at this rate). False refuses the stage.
bool stageOk(const float *p, uint64_t laneMask, double rate);
// Control thread. Bytes of stage-shared state.
size_t sharedBytes(const float *p, uint64_t laneMask, double rate);
// Control thread, at build (arena zeroed). Lays out and plans the engine.
void init(SnapHeader *h, const StageRec &r);
// Realtime thread. Runs the stage in place on the mask lanes.
void run(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING;
// Frames of latency (one STFT frame).
uint32_t latency(double rate) N60_RT_NONBLOCKING;
// Frames of input the output depends on, including the strength warm-up: the silent warm of a new or changed stage.
uint32_t historyFrames(double rate) N60_RT_NONBLOCKING;
// Frames after the stage's input becomes exact zero until every mask lane it writes is exact zero and stays so (the idle
// render keeps this stage running, class Keep, so its zero output must not reach the skipped stages after it). From the
// shared state set at init.
uint32_t idleTail(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;
// Control thread. Fills the readback from the stage's shared state.
void read(const SnapHeader *h, const StageRec &r, uint32_t &state, float &strength, float &passMix, uint32_t &latencyFrames,
          uint32_t &laneCount, uint64_t &engagements);

}  // namespace n60::upmixstage

#endif
