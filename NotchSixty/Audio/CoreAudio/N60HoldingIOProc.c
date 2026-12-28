#include "N60HoldingIOProc.h"

#include <stdatomic.h>
#include <stdlib.h>

struct N60HoldingFlag {
    atomic_uint_fast32_t runs;
};

N60HoldingFlag *N60HoldingFlagCreate(void) {
    N60HoldingFlag *flag = malloc(sizeof(N60HoldingFlag));
    if (flag) atomic_init(&flag->runs, 0);
    return flag;
}

void N60HoldingFlagDestroy(N60HoldingFlag *flag) {
    free(flag);
}

uint32_t N60HoldingFlagRunCount(const N60HoldingFlag *flag) {
    return (uint32_t)atomic_load_explicit(&((N60HoldingFlag *)flag)->runs, memory_order_relaxed);
}

static OSStatus holdingIOProc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                              const AudioTimeStamp *inputTime, AudioBufferList *output, const AudioTimeStamp *outputTime,
                              void *client) {
    (void)device; (void)now; (void)input; (void)inputTime; (void)output; (void)outputTime;
    atomic_fetch_add_explicit(&((N60HoldingFlag *)client)->runs, 1, memory_order_relaxed);
    return noErr;
}

OSStatus N60HoldingIOProcCreate(AudioObjectID device, N60HoldingFlag *flag, AudioDeviceIOProcID *outProc) {
    return AudioDeviceCreateIOProcID(device, holdingIOProc, flag, outProc);
}
