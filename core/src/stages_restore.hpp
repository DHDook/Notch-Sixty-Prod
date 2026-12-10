// libn60core ABI v62 dynamics restore stage (E38 S13; docs/epics/E38.md design note I7): N60_STAGE_DYN_RESTORE, three-band
// upward expansion and transient restore with a look-ahead safety ceiling. Declarations shared with snapshot.cpp, graph.cpp
// and idle.cpp, which own the arena layout, the stage table, the readback API and the idle tails.
#ifndef N60_CORE_STAGES_RESTORE_HPP
#define N60_CORE_STAGES_RESTORE_HPP

#include "snapshot.hpp"
#include "platform/rt.hpp"

namespace n60 {

bool isRestoreKind(uint32_t kind) N60_RT_NONBLOCKING;

// Pure range check of one parameter, shared by build-time validation, live edits and n60_restore_build_params.
bool restoreParamOk(uint32_t idx, float value, double sampleRate);

// Control thread. Checks lanes (a mask), parameter count, ranges, corner order and the excluded lane.
n60_status validateRestoreStage(const n60_stage_desc &s, double sampleRate, uint32_t outputChannels);

// Control thread. Bytes of per-lane state (0: everything is in the shared block) and of stage-shared state.
void restoreSizes(const n60_stage_desc &s, double sampleRate, size_t &perLane, size_t &shared);

// Control thread, while the snapshot is being built (arena zeroed, StageRec filled).
void restoreInit(SnapHeader *h, const StageRec &r);

// Any thread. Frames of latency: L = round(1 ms x rate), the safety ceiling's look-ahead.
uint32_t restoreLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;

// Realtime thread, at adopt: a DYN_RESTORE stage of `to` starts from the running state of the stage with the same id in
// `from` when the rate, lane mask, excluded lane and running corners match (filters, detectors, gains, rings, ceiling).
// Bounded copy, no allocation. Returns the bytes copied, charged to the callback budget by the caller.
uint64_t restoreCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING;

// Realtime thread. Runs the stage in place over `frames` frames of its lanes.
void runRestore(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING;

// Live-edit check for one parameter: [13] (the excluded lane) is topology and is not live.
n60_status validateRestoreParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING;

// E23 S5: what the idle tail needs (idle.cpp): the latency, the lowest corner and the detector high-pass (0 = off).
struct RestoreIdle {
    uint32_t latency;
    float lowestCornerHz;
    float detectorHighPassHz;
};
RestoreIdle restoreIdle(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;

// Control thread. Lift and ceiling telemetry (the maxima are reset by the read).
bool readRestore(const SnapHeader *h, uint32_t stageId, n60_restore_readback *out);

// E38 S18: the HPR engine (N60_STAGE_DYN_RESTORE_HPR, restore_hpr/stage.cpp). stages_restore.cpp dispatches every function
// above on the stage kind, so snapshot.cpp, graph.cpp and idle.cpp see one restore family; these are the HPR halves.
bool hprParamOk(uint32_t idx, float value, double sampleRate);
n60_status hprValidateStage(const n60_stage_desc &s, double sampleRate, uint32_t outputChannels);
size_t hprSharedBytes(const n60_stage_desc &s, double sampleRate);
void hprInit(SnapHeader *h, const StageRec &r);
uint32_t hprLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;
uint64_t hprCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING;
void hprRun(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING;
n60_status hprValidateParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING;
// Frames of exact-zero input until the stage's output is exact zero (the idle tail of a keep-running stage).
uint32_t hprIdleFrames(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;
bool hprRead(const SnapHeader *h, const StageRec &r, n60_restore_readback *out);

}  // namespace n60

#endif
