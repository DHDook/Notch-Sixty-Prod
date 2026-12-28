#ifndef N60_HOLDING_IOPROC_H
#define N60_HOLDING_IOPROC_H

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* E36 S10 (G59): the reader of the holding tap. A process tap mutes other apps only while something reads it, so this
 * IOProc exists to read and does nothing else: it ignores its buffers and counts that it has run.
 *
 * Realtime: one relaxed atomic add; no allocation, lock or call. Latency, sample rate and channel count: it processes no
 * audio, so none apply. Reset: a flag is used for one IOProc and destroyed after it. Create and destroy are control plane. */
typedef struct N60HoldingFlag N60HoldingFlag;

N60HoldingFlag * _Nullable N60HoldingFlagCreate(void);
void N60HoldingFlagDestroy(N60HoldingFlag * _Nonnull flag);
/* How often the reader has run; a count that stops rising is a reader that stopped, and with it the mute. */
uint32_t N60HoldingFlagRunCount(const N60HoldingFlag * _Nonnull flag);

OSStatus N60HoldingIOProcCreate(
    AudioObjectID device, N60HoldingFlag * _Nonnull flag, AudioDeviceIOProcID _Nullable * _Nonnull outProc);

#ifdef __cplusplus
}
#endif

#endif
