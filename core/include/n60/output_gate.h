#ifndef N60_OUTPUT_GATE_H
#define N60_OUTPUT_GATE_H

/* Output start gate (E21 S12 part 4, G34): the stereo bridge holds its output silent until enough input is buffered,
 * then fades in over a configured number of frames, and re-arms after an underrun. Ported from the bridge's gate fields.
 * Allocation: Create/Destroy only (control thread). Evaluate, Close, Rearm and LatchFade are wait-free and lock-free.
 * Synchronisation: the control thread writes the minimum and fade length (the fade pair under an even/odd sequence);
 * the output callback is the only caller of Evaluate, Rearm and LatchFade. Latency: none added. Rate: independent
 * (counts frames). Reset: control thread, callbacks stopped. */
#include <stdbool.h>
#include <stdint.h>

#include "n60/host.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct N60OutputGate N60OutputGate;

N60OutputGate * _Nullable N60OutputGateCreate(void);
void N60OutputGateDestroy(N60OutputGate * _Nullable gate);
/* Open, minimum 0, fade 0, sequence 0. */
void N60OutputGateReset(N60OutputGate * _Nonnull gate);
/* Control thread. minimumBufferedFrames == 0 leaves the gate open. */
void N60OutputGateConfigure(N60OutputGate * _Nonnull gate, uint32_t minimumBufferedFrames, uint32_t fadeInFrames);
bool N60OutputGateIsOpen(const N60OutputGate * _Nonnull gate) N60_HOST_EFFECTS;
uint32_t N60OutputGateFadeInFrames(const N60OutputGate * _Nonnull gate);
/* Callback: while closed, opens the gate when `availableFrames` reaches the minimum (and, when not adaptive, also
 * `blockFrames`). Returns whether the gate is open afterwards. */
bool N60OutputGateEvaluate(N60OutputGate * _Nonnull gate, uint64_t availableFrames, uint32_t blockFrames, bool adaptive) N60_HOST_EFFECTS;
/* Callback: closes the gate and restarts the startup fade in `fade` (underrun or partial adaptive block). */
void N60OutputGateRearm(N60OutputGate * _Nonnull gate, n60_host_fade * _Nonnull fade) N60_HOST_EFFECTS;
/* Callback: adopts a new fade length published by Configure into `fade`, once per command (seqlock read). */
void N60OutputGateLatchFade(const N60OutputGate * _Nonnull gate, n60_host_fade * _Nonnull fade) N60_HOST_EFFECTS;

#ifdef __cplusplus
}
#endif
#endif
