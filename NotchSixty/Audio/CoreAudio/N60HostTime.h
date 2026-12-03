#ifndef N60HostTime_h
#define N60HostTime_h

#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/HostTime.h>

// E37 S2b (Q7): the one conversion from an IOProc time stamp to host seconds, shared by the satellite outputs and both
// capture-to-output bridges. Returns the seconds of `stamp`, else of `fallback` (the IOProc's `inNow`), else 0.0 when
// neither carries a valid host time; the clock core counts a 0 as an invalid block and its DLL ignores it.
// Realtime: arithmetic and one host-time conversion; no allocation, lock or system call that blocks; sample-rate and
// channel independent; stateless.
static inline double N60HostSecondsFromStamps(const AudioTimeStamp * _Nullable stamp, const AudioTimeStamp * _Nullable fallback) {
    const AudioTimeStamp *t = stamp;
    if (t == NULL || (t->mFlags & kAudioTimeStampHostTimeValid) == 0u) t = fallback;
    if (t == NULL || (t->mFlags & kAudioTimeStampHostTimeValid) == 0u) return 0.0;
    return (double)AudioConvertHostTimeToNanos(t->mHostTime) * 1.0e-9;
}

#endif
