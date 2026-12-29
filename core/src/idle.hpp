// E23 S5a (graph ABI v53): idle render path. Which stage kinds may be skipped when the input is exact digital zero, how
// long each takes to fall silent (tailFrames), and what forbids idling. Portable, no platform dependence.
//
// Allocation: none (all functions are arithmetic over the snapshot and the caller's buffers). Synchronisation: none; the
// functions run on the realtime thread (idleComputeTails also at snapshot build, on the control thread, before
// publication). Latency: unchanged. Rates: any (tails are in frames and scale with the snapshot rate). Channels: any.
// Reset behaviour: none needed. Idle skips whole blocks while every audited stage holds its state, and state that decays
// is below 2^-24 at entry (design note S5, Q13 as built: see docs/epics/E23.md).
//
// Frozen-state proof (E23 S5c, G61). While idle, Safe stages are skipped and their state is held. Entry needs the exact-zero
// input to have lasted max(idleTailFrames, 100 ms) and the last output block at or below 2^-24. The full wait of the graph
// is the sum of the structural tails (FIR, delay, ring) plus twice the slowest recursive tail, each derived from the live
// parameters (idleStageTail), so once it has passed every ring has flushed and every recursive state, gain smoother and
// ramp has fallen to within 2^-24 of rest.
//
// Audible and control tails (E23 S5e). Some kinds keep state that makes no sound on zero input but settles far more slowly
// than their audio path: detectors, gain smoothers, measurements and releases (idleSettles). Entry waits only for their
// audible part (rings, filters in the signal path, ramps, look-ahead; StageRec::audibleTail), giving idleTailFrames. While
// idle those stages keep moving until the silence reaches the full wait (idleSettleFrames), and are held only then: their
// state is skipped at the same point as if entry had waited for it, and waking costs nothing extra.
// How they move (E23 S5f): LOUDNESS and PROTECTION, once their filters and rings are silent, advance only the control
// recurrences, block by block (restLoudness, systemProtectionRest): the render's own scalar arithmetic, frame by frame, so
// the state is what a render would have left, without the filters, the oversampling, the gain application or the lane writes.
// The other settling kinds render in full on zero lanes, with
// their output zeroed. Kinds not in idleSettles have audibleTail == tailFrames. A held state that is at rest differs from a never-idle twin's by at most that residue per stage, which is
// the resume bound (4 x 2^-24) test_idle checks per kind, in a worst-case cascade, and after 1 s and 60 s of silence.
// Kinds that learn in silence (the denoiser profile) are held by design (Q12). Kinds not yet audited refuse idle.
#ifndef N60_CORE_IDLE_HPP
#define N60_CORE_IDLE_HPP

#include "snapshot.hpp"
#include "platform/rt.hpp"

namespace n60 {

constexpr float kIdleEntryPeak = 5.9604645e-8f;  // 2^-24
constexpr double kIdleMinHoldSeconds = 0.1;

enum class IdleClass : uint8_t {
    Safe,       // audited: zero in gives zero out, and a settled stage skipped for any time resumes within the tail bound
    Keep,       // runs on the zero lanes during idle (meters, input-over detector, analyser taps, thermal limiter, upmix)
    Blocker,    // may produce a signal or hold state a skip would break; see idleBlockers
    Unaudited,  // not yet reviewed: refuses idle (a safe failure)
};

IdleClass idleClassOf(uint32_t kind) N60_RT_NONBLOCKING;

// Frames after the stage's input becomes exact zero until its output stays below 2^-24 (Q11). From the live parameter
// targets, so it can be called again after a record is applied. 0 for memoryless stages.
uint32_t idleStageTail(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;

// E23 S5e: kinds that go on running while idle until their control state has settled.
bool idleSettles(uint32_t kind) N60_RT_NONBLOCKING;

// Sets every StageRec::tailFrames and audibleTail, SnapHeader::idleTailFrames, idleSettleFrames and idleEntryPeak.
void idleComputeTails(SnapHeader *h) N60_RT_NONBLOCKING;

// E23 S5c: re-derives only the stages whose live parameters changed (StageRec::tailDirty) and re-aggregates; returns whether
// any stage was dirty. Cost follows the changed stages, not the chain.
bool idleRefreshTails(SnapHeader *h) N60_RT_NONBLOCKING;

// N60_IDLE_BLOCK_* bits for the snapshot's present state (0 = nothing forbids idle).
uint32_t idleBlockers(const SnapHeader *h) N60_RT_NONBLOCKING;

// True when every sample of the first `channels` input lanes is +0 or -0 (NaN and Inf are not silent).
bool idleInputSilent(const float *const *in, uint32_t channels, uint32_t frames) N60_RT_NONBLOCKING;

// True when every sample of the first `channels` lanes has |x| <= bound. NaN is not at or below any bound.
bool idleAtOrBelow(const float *const *lanes, uint32_t channels, uint32_t frames, float bound) N60_RT_NONBLOCKING;

}  // namespace n60

#endif
