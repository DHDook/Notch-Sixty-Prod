// E14 S1 (method revised in S1b): stereo upmix engine (n60/upmix.h). STFT inter-channel correlation mask splitting
// primary from ambience, level-only role-based panning, seeded decorrelators. The realtime stage (E14 S2) wraps this class.
//
// Realtime documentation (docs/REALTIME_RULES.md):
//  - allocation: none. init lays the engine out in caller-owned memory (arenaFloats floats): the UPMIX graph stage gives it
//    the snapshot arena (E14 S2, G3), the offline API one heap block. process, setStrength and reset allocate nothing.
//  - synchronisation: none. One audio thread calls process; setStrength stores a float the same thread reads (the stage
//    publishes it through the snapshot path).
//  - latency: one STFT frame (frameLength() samples), the same on every lane, at every strength.
//  - sample rate: 8 kHz..768 kHz, frame length 1024 * 2^round(log2(rate / 48 kHz)) (fixed in time, about 21 to 23 ms).
//  - channels: two input lanes; output lanes follow the configured roles. The LFE lane is never written (zero).
//  - denormals: the engine does not set FTZ/DAZ; the UPMIX stage runs inside n60_graph_process, under the core floating-point
//    guard (platform/fpenv.hpp).
//  - cost: one whole frame (2 forward, 5 inverse transforms) runs in the callback that completes each hop (measured in E14 S2,
//    G5: docs/epics/E14.md). A frame of exact-zero input skips the transforms and the bin loop (same values, E14 S4 G8). The decorrelators run block-wise, one all-pass section over a run of samples at a time.
//    setStrength takes effect at the next hop. init is called once per memory block.
//  - input: samples beyond +-1e6 or non-finite read as 0.
//  - reset: STFT history, smoothed statistics, decorrelator state and the strength ramp restart from silence.
#ifndef N60_CORE_UPMIX_HPP
#define N60_CORE_UPMIX_HPP

#include <cstddef>
#include <cstdint>

#include "n60/upmix.h"
#include "../platform/rt.hpp"

namespace n60::upmix {

constexpr uint32_t kMaxAmbientPerSide = 8;
constexpr uint32_t kDecorStages = 4;

class Engine {
public:
    // Floats of memory init needs for this configuration (0 for a bad configuration). Control thread.
    static size_t arenaFloats(const n60_upmix_config &config);
    // Control thread. Lays the engine out in `arena` (at least arenaFloats(config) floats, 16-byte aligned, owned by the
    // caller and outliving the engine) and plans; false for a bad configuration or too little memory.
    bool init(const n60_upmix_config &config, float *arena, size_t floats);
    // Restarts from silence; the strength ramp snaps to the target.
    void reset() N60_RT_NONBLOCKING;
    // Live, ramped (about 50 ms) to the target; clamps to 0..1, non-finite reads as 0.
    void setStrength(float strength) N60_RT_NONBLOCKING;
    // `frames` samples of input to channelCount output lanes (out[c] has `frames` floats). Non-finite input reads as 0.
    void process(const float *left, const float *right, float *const *out, uint32_t frames) N60_RT_NONBLOCKING;

    uint32_t frameLength() const { return n_; }
    uint32_t latencyFrames() const { return n_; }
    uint32_t channelCount() const { return channels_; }
    // Strength the last frame used (the ramped target times the warm-up fade), for readback.
    float effectiveStrength() const { return effective_; }

    static uint32_t frameLengthFor(double sampleRate) N60_RT_NONBLOCKING;
    // Frames after the input becomes exact zero until every output lane is exact zero (under flush-to-zero) and stays so:
    // the STFT flush and the decorrelators' decay (E14 S4, G8). Control thread, after init; 0 before.
    uint32_t quietTailFrames() const;
    // Frames of programme a fresh engine needs to reach its full strength: one frame plus the warm-up in whole hops.
    static uint32_t settleFramesFor(double sampleRate) N60_RT_NONBLOCKING;

private:
    struct Decor {
        uint32_t lane = 0;
        uint32_t delay[kDecorStages] = {};
        uint32_t pos[kDecorStages] = {};
        float g[kDecorStages] = {};
        float *buf[kDecorStages] = {};
    };

    // Lays out the decorrelators and returns the floats they need (sets delays and gains). Control thread.
    static uint32_t planDecorrelators(const n60_upmix_config &config, Decor *left, uint32_t &leftCount, Decor *right,
                                      uint32_t &rightCount, int32_t &laneFl, int32_t &laneFr, int32_t &laneC, bool &ok);
    void runFrame() N60_RT_NONBLOCKING;
    // Runs the all-pass cascade of d over buf[0..n) in place, one section at a time (bit-identical to the per-sample form).
    static void decorrelateBlock(Decor &d, float *buf, uint32_t n) N60_RT_NONBLOCKING;

    uint32_t n_ = 0, hop_ = 0, bins_ = 0, kMax_ = 0, channels_ = 0;
    double fs_ = 0;
    float smoothA_ = 0, strengthA_ = 0, target_ = 0, current_ = 0, effective_ = 0;
    uint32_t warmFrames_ = 0, warmNeeded_ = 0, hopCount_ = 0, inPos_ = 0, fifoW_ = 0, fifoR_ = 0;
    int32_t laneFl_ = -1, laneFr_ = -1, laneC_ = -1;
    uint32_t leftCount_ = 0, rightCount_ = 0;
    float leftGain_ = 0, rightGain_ = 0;
    Decor left_[kMaxAmbientPerSide], right_[kMaxAmbientPerSide];

    // Arena slices.
    float *inL_ = nullptr, *inR_ = nullptr;      // input rings, n floats each
    float *wnd_ = nullptr, *synth_ = nullptr;    // analysis and synthesis windows
    float *specL_ = nullptr, *specR_ = nullptr;  // n + 2 floats each (forwardReal output)
    float *out_[5] = {};                         // inverse buffers: L, C, R, ambience left, ambience right (n + 2)
    float *ola_[5] = {};                         // overlap-add accumulators, n each
    float *fifo_[5] = {};                        // finished samples, n each (ring, mask n - 1)
    float *pll_ = nullptr, *prr_ = nullptr, *plr_ = nullptr;  // smoothed E|L|^2, E|R|^2, Re E[L R*], bins each
    void *plan_ = nullptr;
};

}  // namespace n60::upmix

#endif
