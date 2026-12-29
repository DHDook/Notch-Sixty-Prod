// libn60core ABI v4 system stages (E6 S5): bass management, ambient compensation,
// speaker crossfeed, crosstalk cancellation, headphone DSP, pause gate,
// protection, mute and the ANC points (howl guard, injection, reference capture).
// Declarations shared with snapshot.cpp, which owns the arena layout and stage table.
#ifndef N60_CORE_STAGES_SYSTEM_HPP
#define N60_CORE_STAGES_SYSTEM_HPP

#include "snapshot.hpp"
#include "jobs.hpp"
#include "platform/rt.hpp"

namespace n60 {

bool isSystemKind(uint32_t kind) N60_RT_NONBLOCKING;

// Control thread. Checks lanes, parameter count and ranges of one ABI v4 system stage.
n60_status validateSystemStage(const n60_stage_desc &s, double sampleRate, uint32_t outputChannels);

// Control thread. Bytes of per-lane state and of stage-shared state (rate dependent). `outputChannels` sizes the BASS_MGMT
// phase-mode delay rings (ABI v61); the per-lane size never depends on it.
void systemSizes(const n60_stage_desc &s, double sampleRate, uint32_t outputChannels, size_t &perLane, size_t &shared);

// Control thread, while the snapshot is being built (arena zeroed, StageRec filled).
void systemInit(SnapHeader *h, const StageRec &r);

// Realtime thread. Runs the stage in place over `frames` frames of the output lanes.
void runSystem(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING;

// E23 S5f, idle graph only: advances the protection stage's control state (limiter release, auto-release sustain, window,
// gain rider, readbacks) by `frames` frames of exact-zero input without filtering or writing the lanes, with the result a
// render would give. False, with nothing done, while a filter history or ring still holds signal, a parameter has moved, a
// lane is not silent or the stage is bypassed. No allocation, no locks.
bool systemProtectionRest(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING;

// Realtime thread. E20 S10b: PROTECTION with its lanes as jobs (oversample and clip per lane, the limiter across lanes on
// this thread, then limiter output and downsample per lane). Bit-identical to runSystem. False (nothing done) when the stage
// cannot run that way (bypass, no oversampling, the gain rider engaged); the caller then runs it serially.
bool systemProtectionParallel(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames, JobHost &jobs) N60_RT_NONBLOCKING;
// Control thread (snapshot build). True when the stage can ever run through systemProtectionParallel (static parameters).
bool systemProtectionEligible(const SnapHeader *h, const StageRec &r);
// Any thread. One lane job of a PROTECTION step (mode 1: up, clip; mode 2: look-ahead delay and gain; mode 3: down).
void systemProtectionJob(void *ctx, uint32_t mode, uint32_t lane) N60_RT_NONBLOCKING;

// E20 R3: stages whose lanes are independent and run as phase jobs next to the FIR lanes (AMBIENT). Prepare and Finish run on the
// calling thread before and after the lane jobs; Run processes one lane (any thread). Bit-identical to runSystem.
bool systemLaneParallel(const StageRec &r) N60_RT_NONBLOCKING;
void systemLanePrepare(SnapHeader *h, StageRec &r) N60_RT_NONBLOCKING;
void systemLaneRun(SnapHeader *h, const StageRec &r, uint32_t laneIndex, float *buf, uint32_t frames) N60_RT_NONBLOCKING;
void systemLaneFinish(SnapHeader *h, StageRec &r, uint32_t frames) N60_RT_NONBLOCKING;

// Pure range and liveness check for one parameter (see validateParam).
n60_status validateSystemParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING;

// Frames of latency one lane of this stage adds.
uint32_t systemLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;
// ABI v61 (E38 S8): true when the stage's latency applies to every output lane, not only its mask (BASS_MGMT in a phase
// mode delays the lanes it does not filter so they stay aligned).
bool systemLatencyAllLanes(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;
// ABI v61: frames of input history a BASS_MGMT phase-mode stage's output depends on (256 + the longer FIR), 0 otherwise.
// The silent warm of a new snapshot and the idle tail use it.
uint32_t systemHistoryFrames(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;

// E38 S47 (G180): the stage's gain rider is switched off and still lets go over its own time; idling would freeze it there.
bool protectionIdleBlocked(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING;

// Realtime thread. A rebuild starts: every ANC injection stage of this snapshot begins its 10 ms
// mute ramp and stays held until the host posts a new re-arm revision (any revision already present is
// absorbed). silentNow starts the hold at zero for an instance that has not yet been audible. Returns how
// many stages.
uint32_t systemRebuildMute(SnapHeader *h, bool silentNow) N60_RT_NONBLOCKING;

// Realtime thread. ABI v12: a protection stage that continues from the live snapshot keeps the gain rider's
// sustained reduction and attenuation (the limiter and half-band state restart, as before).
// Returns the bytes copied, for the caller to charge to the callback budget (G38).
uint64_t systemRiderCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING;

// Realtime thread. The protection part of the readings across a rebuild (`beginReadings` to `foldReadings`, snapshot.hpp):
// hard-limit events, true peaks and the deepest limiter and rider reduction. Bounded (lanes squared, at most the graph's
// channels), no allocation, no lock. `same` is the stage of `other` that continues `r`, or null.
void holdProtectionReadings(SnapHeader *h, const StageRec &r, bool hold) N60_RT_NONBLOCKING;
// `was`, `now`: the latency of each lane after the stage in either graph. Returns the difference in frames.
int64_t beginProtectionReadings(SnapHeader *live, const StageRec &a, const uint32_t *was, SnapHeader *next, const StageRec &r,
                                const uint32_t *now) N60_RT_NONBLOCKING;
void commitProtectionReadings(SnapHeader *h, const StageRec &r, SnapHeader *other, const StageRec *same, bool otherHeard, uint64_t played,
                              uint32_t frames) N60_RT_NONBLOCKING;
void commitNewProtectionLanes(SnapHeader *next, const StageRec &r, const StageRec &was) N60_RT_NONBLOCKING;
void hearProtectionReadings(SnapHeader *live, const StageRec &was, SnapHeader *next, const StageRec &r) N60_RT_NONBLOCKING;
uint64_t foldProtectionReadings(SnapHeader *from, const StageRec &src, SnapHeader *to, const StageRec &dst) N60_RT_NONBLOCKING;

// Control thread. ABI v70: the gain and state of a PAUSE_GATE stage; false for an id that is not one.
bool readGate(SnapHeader *h, uint32_t stageId, n60_gate_readback *out);

// Control thread. Protection limiter and true-peak readback (ABI v8); false for other kinds or lanes.
bool coversProtectionLane(const StageRec &r, uint32_t lane);
bool readThermalDynamics(SnapHeader *h, const StageRec &r, uint32_t lane, n60_dynamics_readback *out);
bool readProtectionDynamics(SnapHeader *h, const StageRec &r, uint32_t lane, n60_dynamics_readback *out);

// Control thread. Howl guard status and capture ring reads (immutable fields plus atomics).
bool readGuardStatus(const SnapHeader *h, uint32_t stageId, n60_guard_status *out);
n60_status readCapture(const SnapHeader *h, uint32_t stageId, uint32_t lane, uint64_t startSample, float *dst,
                       uint32_t frames, uint64_t *written);

}  // namespace n60

#endif
