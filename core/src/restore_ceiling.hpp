// E38 S18: the dynamics-restore safety ceiling's look-ahead queue, shared by the gain engine (stages_restore.cpp, kind 58)
// and the HPR engine (restore_hpr/stage.cpp, kind 59). docs/epics/E38.md, I7 design note point 3 and I7b point 5.
//
// Per frame the caller quantises the largest c in [0, 1] that keeps |r + c d| <= T = max(C, |r|) on every lane to
// q = floor(c 2^24) (kOne when the lift is not cut) and pushes it. push() keeps the minimum of q over the last Lc + 1 frames
// (a monotone deque) and averages that minimum over Lc + 1 frames (a boxcar), returning A in 2^-24 units. The applied c(t)
// is <= A(t); every window of A that reaches the output sample of frame s (applied Lc frames later) covers frame s, so
// A(s + Lc) <= q(s): the ceiling holds exactly. The caller smooths c (falls to A at once, rises toward it over its release).
//
// Realtime documentation (docs/REALTIME_RULES.md):
//  - allocation: none. The three arrays (Lc + 1 entries each) are caller-owned (the stage's snapshot arena).
//  - synchronisation: none. One audio thread owns the state.
//  - latency: the caller's Lc frames. Sample rate and channels: not applicable (one value per frame, the group's minimum).
//  - reset: rest() (c = 1, empty queue, full boxcar).
#ifndef N60_CORE_RESTORE_CEILING_HPP
#define N60_CORE_RESTORE_CEILING_HPP

#include <cstdint>

#include "platform/rt.hpp"

namespace n60::restore_ceiling {

constexpr uint32_t kOne = 1u << 24;  // c = 1 in the ceiling's fixed point

// Running state; plain data, so it is carried across a rebuild by copying (together with the three arrays).
struct State {
    uint32_t dqHead, dqCount, boxPos, frame;
    uint64_t boxSum;
};

// Rest state: an empty min queue (absent entries count as 2^24, the largest value) and a full boxcar.
inline void rest(State &s, uint32_t *box, uint32_t lc) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i <= lc; ++i) box[i] = kOne;
    s.boxSum = uint64_t(lc + 1) * kOne;
    s.boxPos = 0;
    s.dqHead = s.dqCount = 0;
}

// Pushes q (frame s.frame) and returns A in 2^-24 units.
inline uint32_t push(State &u, uint32_t *val, uint32_t *idx, uint32_t *box, uint32_t lc, uint32_t q) N60_RT_NONBLOCKING {
    const uint32_t cap = lc + 1;
    while (u.dqCount != 0 && val[(u.dqHead + u.dqCount - 1) % cap] >= q) --u.dqCount;
    const uint32_t at = (u.dqHead + u.dqCount) % cap;
    val[at] = q;
    idx[at] = u.frame;
    ++u.dqCount;
    while (u.frame - idx[u.dqHead] > lc) {
        u.dqHead = (u.dqHead + 1) % cap;
        --u.dqCount;
    }
    const uint32_t m = val[u.dqHead];
    u.boxSum = u.boxSum - box[u.boxPos] + m;
    box[u.boxPos] = m;
    u.boxPos = u.boxPos + 1 == cap ? 0u : u.boxPos + 1;
    ++u.frame;
    return static_cast<uint32_t>(u.boxSum / cap);
}

}  // namespace n60::restore_ceiling

#endif
