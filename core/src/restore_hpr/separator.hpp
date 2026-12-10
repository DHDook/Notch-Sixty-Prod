// E38 S17 (docs/epics/E38.md, I7b design note, points 1 and 7): the harmonic / percussive / residual separator behind the
// planned HPR restore stage. A cascade of two median-filter separations (Fitzgerald, DAFx 2010; Driedger, Mueller and Disch,
// ISMIR 2014), computed on soft masks, so h + p + r equals the delayed input to float rounding. An internal C++ API with no
// stage yet (S18 adds the stage, the output law and the graph ABI).
//
//   Stage A  long frame N1 (4096 at 44.1 and 48 kHz, doubling per rate family to 32768 at 352.8 and 384 kHz), sqrt-Hann, hop
//            N1/4. H = median of |X| over the current and six past frames (causal), P = median over about 500 Hz of
//            bins (an odd count, the same width in Hz at every rate). M_H = H^2 / (H^2 + (beta_A P)^2), beta_A = 3; h = ISTFT(M_H X);
//            rest = x_A - h.
//   Stage B  short frame N2 = N1/16 (256 at 48 kHz up to 2048), hop N2/4, on `rest`. H = median over nine frames (six past and two
//            future), P = median over about 1.5 kHz. M_P = P^2 / (P^2 + (beta_B H)^2), beta_B = 2.5; p = ISTFT(M_P R); r = rest_B - p.
//   Masks are continuous (no threshold). 0/0 (no evidence in a bin) gives mask 0: the bin goes to the residual (stage B) or to
//   the rest (stage A). The masks are linked: |X| of each lane is blended with the group maximum by `link` (1 = every lane
//   uses the maximum, so one mask serves all lanes and the medians run once; below 1 they run per lane). The excluded lane
//   (Q35, the LFE) is not split and is left out of the group: its xd is the input delayed by latencyFrames(), h = p = r = 0.
//
// Realtime documentation (docs/REALTIME_RULES.md):
//  - allocation: none. init lays the separator out in caller-owned memory (arenaFloats floats, about 1 MB per lane at 384 kHz,
//    mostly the stage-A frame, history and rings); process, reset and setLink allocate nothing.
//  - synchronisation: none. One audio thread calls process; setLink stores a float that thread reads (the stage publishes it
//    through the snapshot path). Takes effect at the next stage-A frame and the next stage-B hop.
//  - work spreading: the stage-A frame job list (per-lane windowed forward FFT, magnitude plus horizontal-median slices,
//    vertical-median plus mask plus apply slices, per-lane inverse FFT and overlap-add) is spread evenly over the next
//    hop, one stage-B hop apart. A job runs when the input sample counter reaches its slot, and process splits every call
//    at the slots, so the output is bit-identical for every block size. Stage B runs once per its own hop.
//  - latency: latencyFrames() = N1 + N1/4 + N2 + 2 N2/4 (5504 at 48 kHz, 114.7 ms; 119.7 ms with the stage's 5 ms ceiling look-ahead), the same on every lane and at
//    every link. xd, h, p and r are all aligned to it.
//  - sample rate: 8 kHz to 768 kHz; frames follow the rate family (see frameLengthA), so every rate works natively.
//  - channels: 1..64 lanes in, the same out. Lanes are independent apart from the linked masks.
//  - denormals: the separator does not set FTZ/DAZ; the stage runs under the core floating-point guard (platform/fpenv.hpp).
//  - input: samples beyond +-1e6 or non-finite read as 0.
//  - reset: history, rings and accumulators restart from silence; the counters restart.
#ifndef N60_CORE_RESTORE_HPR_SEPARATOR_HPP
#define N60_CORE_RESTORE_HPR_SEPARATOR_HPP

#include <cstddef>
#include <atomic>
#include <cstdint>

#include "../platform/rt.hpp"

namespace n60::restore_hpr {

constexpr uint32_t kMaxLanes = 64;
constexpr uint32_t kHistoryA = 7;       // stage-A horizontal median length (current frame and six past)
constexpr uint32_t kHistoryB = 9;       // stage-B horizontal median length (six past, the centre, two future; G-S17 recommends 9, plan 5)
constexpr uint32_t kSlotsPerHop = 16;   // stage-B hops per stage-A hop (N1 / N2)
constexpr uint32_t kMagSlices = 4;      // job slices: magnitude and horizontal median
constexpr uint32_t kMaskSlices = 8;     // job slices: vertical median, mask and apply
constexpr float kBetaA = 3.0f;
constexpr float kBetaB = 2.5f;
constexpr double kSpanAHz = 500.0;      // vertical median span, stage A
constexpr double kSpanBHz = 1500.0;     // vertical median span, stage B

struct Config {
    double sampleRate = 48000.0;
    uint32_t lanes = 2;          // 1..kMaxLanes
    uint32_t excludedLane = 0;   // 0 = none, else the excluded lane + 1
};

static_assert(std::atomic<float>::is_always_lock_free, "link_ must be lock-free on the audio thread");

class Separator {
public:
    // Stage-A frame length N1 (0 for a rate outside 8 kHz..768 kHz) and stage-B frame length N1 / 16.
    static uint32_t frameLengthA(double sampleRate) N60_RT_NONBLOCKING;
    static uint32_t frameLengthB(double sampleRate) N60_RT_NONBLOCKING { return frameLengthA(sampleRate) / kSlotsPerHop; }
    // N1 + N1/4 + N2 + 2 N2/4: samples between an input sample and its output (0 for a bad rate).
    static uint32_t latencyFor(double sampleRate) N60_RT_NONBLOCKING;
    // Odd vertical-median widths in bins (about kSpanAHz and kSpanBHz).
    static uint32_t verticalWidthA(double sampleRate) N60_RT_NONBLOCKING;
    static uint32_t verticalWidthB(double sampleRate) N60_RT_NONBLOCKING;

    // Floats of memory init needs (0 for a bad configuration). Control thread.
    static size_t arenaFloats(const Config &config);
    // Control thread. Lays the separator out in `arena` (arenaFloats(config) floats, 16-byte aligned, owned by the caller and
    // outliving it) and plans; false for a bad configuration or too little memory.
    bool init(const Config &config, float *arena, size_t floats);
    // Zeroes the whole arena (about 1 MB per lane at 384 kHz): call it from a control or fade-out point, never from a
    // latency-critical callback. Allocation-free. Also restores link 1.
    void reset() N60_RT_NONBLOCKING;
    // Live; clamps to 0..1, non-finite reads as 0.
    void setLink(float link) N60_RT_NONBLOCKING;
    // `frames` samples per lane. in[c] must be non-null for every lane (including the excluded one) and is read; per-callback peak work scales with lanes and N1 (stage B and one stage-A job can land in the same callback; S18 caps lanes or splits per lane); xd[c], h[c], p[c] and r[c] (each array and each pointer may be null to skip)
    // receive the delayed input and its three parts. Output arrays must not alias the input.
    // `e` (optional, E38 S18) receives the remix: ISTFT_B(M_P . gm1 . R), the percussive part with the per-bin gain minus one
    // that remixGain() holds, aligned with xd, h, p and r (0 for the excluded lane). While every gm1 value is 0 (and for four hops
    // after) the second inverse transform is skipped and e is exactly 0.
    void process(const float *const *in, float *const *xd, float *const *h, float *const *p, float *const *r, uint32_t frames,
                 float *const *e = nullptr) N60_RT_NONBLOCKING;

    // E38 S18. Per stage-B bin (binsB() values) gain minus one applied to the percussive part by `e`; the caller writes it
    // between process calls (the next stage-B hop reads it).
    float *remixGain() { return gm1_; }
    uint32_t binsB() const { return binsB_; }
    // Mean over the separated lanes of the percussive bin power |M_P R|^2 at the last stage-B hop (binsB() values).
    const float *percussivePower() const { return percPow_; }
    // Input samples until the next stage-B hop (1..hop). A process call of at most this many frames never straddles one.
    uint32_t slotRemaining() const { return hop2_ - slotPos_; }
    uint32_t slotPosition() const { return slotPos_; }
    uint32_t hopB() const { return hop2_; }
    size_t stateFloats() const { return stateFloats_; }
    // Sums of h^2, p^2 and r^2 over the separated lanes and samples since the last call, then cleared.
    void takeEnergy(double out[3]) N60_RT_NONBLOCKING {
        for (int i = 0; i < 3; ++i) {
            out[i] = energy_[i];
            energy_[i] = 0.0;
        }
    }
    // Modelled work (floating-point operation estimates, not time) of the last process call, for the per-callback bound.
    uint64_t workLastCall() const { return workLast_; }
    // Control or realtime thread at a rebuild: continue from `from`'s running state when both were initialised with the same
    // configuration. Copies the mutable arena (about 1 MB per lane at 384 kHz) and the counters; false when they differ.
    bool copyStateFrom(const Separator &from) N60_RT_NONBLOCKING;

    uint32_t latencyFrames() const { return latency_; }
    uint32_t frameLengthA() const { return n1_; }
    uint32_t frameLengthB() const { return n2_; }
    uint32_t laneCount() const { return lanes_; }
    // Stage-A jobs per frame and the slot (0..kSlotsPerHop-1, one stage-B hop each) job j runs in, for tests of the spread.
    uint32_t jobCount() const { return jobs_; }
    static uint32_t jobSlot(uint32_t job, uint32_t jobs) N60_RT_NONBLOCKING { return static_cast<uint32_t>(static_cast<uint64_t>(job) * kSlotsPerHop / jobs); }
    // Jobs run by the last process call (a cost proxy for the per-callback bound).
    uint32_t jobsRunLastCall() const { return jobsLast_; }

private:
    struct Lane {
        bool active = false;
        float *inRing = nullptr;                 // R = N1 + N1/4 floats: the input; its oldest sample is x_A
        float *spec = nullptr;                   // N1 + 2
        float *ola = nullptr, *fifo = nullptr;   // N1 each
        float *hist = nullptr;                   // kHistoryA * binsA magnitudes
        float *hmed = nullptr;                   // binsA
        float *xAd = nullptr, *hAd = nullptr, *rest = nullptr;  // D = N2 + 2 N2/4 each
        float *specB = nullptr;                  // 3 * (N2 + 2)
        float *outB = nullptr;                   // N2 + 2
        float *olaB = nullptr, *fifoB = nullptr; // N2 each
        float *histB = nullptr;                  // kHistoryB * binsB
        float *hmedB = nullptr;                  // binsB
        float *exRing = nullptr;                 // excluded lane: latency_ floats
        float *outE = nullptr;                   // N2 + 2 (the remix spectrum)
        float *olaE = nullptr, *fifoE = nullptr; // N2 each
    };

    void startFrameA() N60_RT_NONBLOCKING;
    void finishFrameA() N60_RT_NONBLOCKING;
    void runJob(uint32_t job) N60_RT_NONBLOCKING;
    void magSlice(uint32_t slice) N60_RT_NONBLOCKING;
    void maskSlice(uint32_t slice) N60_RT_NONBLOCKING;
    void stepB() N60_RT_NONBLOCKING;

    uint32_t n1_ = 0, n2_ = 0, hop1_ = 0, hop2_ = 0, binsA_ = 0, binsB_ = 0, ringA_ = 0, delayD_ = 0, latency_ = 0;
    uint32_t lanes_ = 0, activeCount_ = 0, halfA_ = 0, halfB_ = 0, jobs_ = 0;
    uint32_t active_[kMaxLanes] = {};
    std::atomic<float> link_{1.0f};  // relaxed: written by setLink, read on the audio thread
    float linkA_ = 1.0f;
    bool sharedA_ = true, frameActive_ = false;
    // Position counters (all lanes advance in lockstep).
    uint32_t slotPos_ = 0, slot_ = 0, posR_ = 0, posD_ = 0, posEx_ = 0;
    uint32_t readA_ = 0, writeA_ = 0, readB_ = 0, writeB_ = 0, frameStartA_ = 0, nextJob_ = 0, jobsLast_ = 0;
    uint32_t curA_ = 0, curB5_ = 0, curB3_ = 0, holdE_ = 0;
    uint64_t workLast_ = 0, workCall_ = 0;
    double energy_[3] = {0.0, 0.0, 0.0};
    float *stateBase_ = nullptr, *gm1_ = nullptr, *percPow_ = nullptr;
    size_t stateFloats_ = 0;
    Lane lane_[kMaxLanes];

    float *wnd1_ = nullptr, *syn1_ = nullptr, *wnd2_ = nullptr, *syn2_ = nullptr;
    float *gmaxA_ = nullptr, *pA_ = nullptr, *gmaxB_ = nullptr, *pB_ = nullptr, *winA_ = nullptr, *winB_ = nullptr;
    float *s1_ = nullptr, *s2_ = nullptr, *s3_ = nullptr, *s4_ = nullptr;  // chunk scratch, N2 / 4 floats each
    void *planA_ = nullptr, *planB_ = nullptr;
};

}  // namespace n60::restore_hpr

#endif
