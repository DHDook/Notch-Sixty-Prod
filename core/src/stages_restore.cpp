// libn60core dynamics restore family (E38; docs/epics/E38.md design notes I7 and I7b). Since graph ABI v65 (E38 S20, Q33)
// the family has one engine, N60_STAGE_DYN_RESTORE_HPR (restore_hpr/stage.cpp). The gain engine, kind 58
// (N60_STAGE_DYN_RESTORE, ABI v62 to v64), is retired: snapshot.hpp lists 58 as a retired kind, so a description naming it
// is refused before any per-kind rule runs and it can never reach the functions below. snapshot.cpp, graph.cpp and idle.cpp
// keep calling one restore family through this file, which forwards to the HPR halves.
//
// Realtime documentation: see restore_hpr/stage.cpp (this file adds no state, no allocation and no synchronisation).
#include "stages_restore.hpp"

namespace n60 {

bool isRestoreKind(uint32_t kind) N60_RT_NONBLOCKING { return kind == N60_STAGE_DYN_RESTORE_HPR; }

n60_status validateRestoreStage(const n60_stage_desc &s, double rate, uint32_t outCh) {
    if (!isRestoreKind(s.kind)) return N60_STATUS_BAD_ARGUMENT;
    return hprValidateStage(s, rate, outCh);
}

void restoreSizes(const n60_stage_desc &s, double rate, size_t &perLane, size_t &shared) {
    perLane = 0;
    shared = hprSharedBytes(s, rate);
}

uint32_t restoreLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING { return hprLatency(h, r); }

void restoreInit(SnapHeader *h, const StageRec &r) { hprInit(h, r); }

uint64_t restoreCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING {
    if (from == nullptr || to == nullptr || from->sampleRate != to->sampleRate) return 0;
    return hprCarry(from, to);
}

void runRestore(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING { hprRun(h, r, lanes, frames); }

n60_status validateRestoreParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING {
    return hprValidateParam(h, r, idx, value);
}

bool readRestore(const SnapHeader *h, uint32_t stageId, n60_restore_readback *out) {
    const StageRec *r = findStage(h, stageId);
    if (r == nullptr || !isRestoreKind(r->kind)) return false;
    return hprRead(h, *r, out);
}

}  // namespace n60
