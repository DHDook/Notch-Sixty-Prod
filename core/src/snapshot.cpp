// libn60core snapshot build and lane stages (E6 S3). Portable C++20: standard library
// only, no Apple framework, compiled without exceptions or RTTI.
//
// Realtime documentation (docs/REALTIME_RULES.md), for runSnapshot and applyParam:
//  - allocation: none. Everything a stage needs lives in the snapshot arena.
//  - synchronisation: none except relaxed atomics for meters; stage state is owned by
//    the realtime thread once the snapshot is published.
//  - latency: GAIN, PEQ, sanitise, meters and M/S add 0 frames; DELAY adds its target.
//  - sample rate: any rate in [8 kHz, 768 kHz]. The ramp window is 5 ms of frames,
//    clamped to 32..4096. PEQ state and coefficients are double precision.
//  - channels: 1..64 lanes; stages address lanes by index; M/S needs two distinct lanes.
//  - reset: a fresh snapshot starts with zero filter and delay memory and meters at 0.
//    There is no in-place reset; a new topology is a new snapshot.
#include "snapshot.hpp"
#include "n60/profile.h"
#include "simd/simd.hpp"
#include "platform/fpenv.hpp"

#include "stages_dsp.hpp"
#include "stages_cleanup.hpp"
#include "stages_image.hpp"
#include "stages_loudness.hpp"
#include "stages_multiband.hpp"
#include "stages_restore.hpp"
#include "stages_generator.hpp"
#include "stages_route.hpp"
#include "stages_mimo.hpp"
#include "stages_matrix.hpp"
#include "stages_system.hpp"
#include "input_overs.hpp"
#include "idle.hpp"
#include "shed.hpp"

#include <algorithm>
#include <cfloat>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <new>
#include <thread>

namespace n60 {
namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr size_t kMaxArenaBytes = size_t(1) << 31;
constexpr size_t kAlign = 16;

struct GainLane {
    float cur;        // value after the last rendered sample
    float step;
    float target;     // ramp destination
    uint32_t remaining;
};

struct DelayLane {
    uint32_t wp;
    uint32_t dCur;
    uint32_t dNew;
    uint32_t xfLeft;
    int32_t pending;
    uint32_t pad[3];
    // followed by float ring[capacity + 1]
};

struct PeqLane {
    double z[N60_PEQ_MAX_SECTIONS][2];
    double zn[N60_PEQ_MAX_SECTIONS][2];  // incoming section state during a coefficient crossfade
};

// Per-section control block, stored in the stage's coefficient region (shared by all lanes).
struct PeqSec {
    double cur[5];       // live coefficients (b0 b1 b2 a1 a2)
    double nxt[5];       // incoming coefficients while xfLeft != 0
    float seen[4];       // parameters the live/incoming design was made from
    uint32_t xfLeft;     // frames left in the crossfade (0 = none)
    uint32_t form;       // type 9 only: the partner's form slot (type 10 slot 3) the design was made with
    uint32_t warmLeft;   // prepared pair only (E33 G125): frames the incoming design still runs unheard before the crossfade
};

struct MeterLane {
    std::atomic<uint32_t> peakBits;  // positive floats order like their bit patterns
    std::atomic<uint32_t> rmsBits;
    std::atomic<uint64_t> overRange;  // ABI v8: samples with |x| > 1.0 since the last read
    // ABI v44 (E33 S10): input overs, METER_IN only. Monotonic count of frames above 0 dBTP while detect = 1; a read never
    // clears it, only the generation parameter does. Carried to the next snapshot at adoption (carryInputOvers).
    std::atomic<uint64_t> inputOvers;
    uint32_t oversGen;      // the generation parameter the count was last cleared for
    uint32_t oversWasOn;    // detect was 1 in the previous block (the history is stale when it was 0)
    OversDetector over;
    // E38 S49/S50 (G192, G196), realtime thread only: while a rebuild runs (`hold`) a block's peak waits here and the readers'
    // values above change only in `commitReadings` (snapshot.hpp).
    HeldCount overs;
    float heldPeak;
    uint32_t hold;
};

n60_status validateInputOversParams(const float *p) {
    const bool detect = p[0] == 0.0f || p[0] == 1.0f;
    const bool gen = p[1] >= 0.0f && p[1] <= 16777216.0f && p[1] == std::floor(p[1]);
    return detect && gen ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

size_t alignUp(size_t v) { return (v + (kAlign - 1)) & ~(kAlign - 1); }

uint32_t floatBits(float v) {
    uint32_t b;
    std::memcpy(&b, &v, sizeof b);
    return b;
}
uint32_t rampFramesFor(double rate) {
    long frames = std::lround(0.005 * rate);
    return static_cast<uint32_t>(std::clamp<long>(frames, 32, 4096));
}

}  // namespace

namespace {
bool peqParallelWorthIt(const StageRec &r, uint32_t frames) N60_RT_NONBLOCKING;  // defined with runPeq
}

// RBJ Audio EQ Cookbook biquads, normalised by a0, in double precision.
// Same forms and limits as the kernel's control-plane design (n60/biquad.h).
bool designBiquad(uint32_t type, double rate, double f, double gainDb, double q, double out[5]) N60_RT_NONBLOCKING {
    if (!std::isfinite(f) || f <= 0.0 || f >= rate * 0.5 || !std::isfinite(gainDb) || gainDb < -24.0 ||
        gainDb > 24.0 || !std::isfinite(q) || q <= 0.0) {
        return false;
    }
    const double w = 2.0 * kPi * f / rate;
    const double cw = std::cos(w);
    const double sw = std::sin(w);
    const double alpha = sw / (2.0 * q);
    double b0 = 0, b1 = 0, b2 = 0, a0 = 1, a1 = 0, a2 = 0;
    switch (type) {
        case 0: {  // peaking
            const double A = std::pow(10.0, gainDb / 40.0);
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A;
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A;
            break;
        }
        case 1: {  // low shelf
            const double A = std::pow(10.0, gainDb / 40.0);
            const double beta = 2.0 * std::sqrt(A) * alpha;
            b0 = A * ((A + 1) - (A - 1) * cw + beta);
            b1 = 2 * A * ((A - 1) - (A + 1) * cw);
            b2 = A * ((A + 1) - (A - 1) * cw - beta);
            a0 = (A + 1) + (A - 1) * cw + beta;
            a1 = -2 * ((A - 1) + (A + 1) * cw);
            a2 = (A + 1) + (A - 1) * cw - beta;
            break;
        }
        case 2: {  // high shelf
            const double A = std::pow(10.0, gainDb / 40.0);
            const double beta = 2.0 * std::sqrt(A) * alpha;
            b0 = A * ((A + 1) + (A - 1) * cw + beta);
            b1 = -2 * A * ((A - 1) + (A + 1) * cw);
            b2 = A * ((A + 1) + (A - 1) * cw - beta);
            a0 = (A + 1) - (A - 1) * cw + beta;
            a1 = 2 * ((A - 1) - (A + 1) * cw);
            a2 = (A + 1) - (A - 1) * cw - beta;
            break;
        }
        case 3:  // low pass
            b0 = (1 - cw) * 0.5; b1 = 1 - cw; b2 = (1 - cw) * 0.5;
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
            break;
        case 4:  // high pass
            b0 = (1 + cw) * 0.5; b1 = -(1 + cw); b2 = (1 + cw) * 0.5;
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
            break;
        case 5:  // notch
            b0 = 1; b1 = -2 * cw; b2 = 1;
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
            break;
        case 6:  // all pass
            b0 = 1 - alpha; b1 = -2 * cw; b2 = 1 + alpha;
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
            break;
        case 7:  // band pass, constant 0 dB peak
            b0 = alpha; b1 = 0; b2 = -alpha;
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
            break;
        default:
            return false;
    }
    if (!std::isfinite(a0) || std::fabs(a0) < 1e-20) return false;
    out[0] = b0 / a0; out[1] = b1 / a0; out[2] = b2 / a0; out[3] = a1 / a0; out[4] = a2 / a0;
    for (int i = 0; i < 5; ++i) {
        if (!std::isfinite(out[i])) return false;
    }
    return true;
}

namespace {

// One PEQ section (ABI v26): types 0..7 as designBiquad, 8 constant-Q peaking (cookbook Q = Q / A, so Q is the classic
// electrical Q), 9 the numerator half and 10 the denominator half of one prepared biquad (see graph.h).
// E23 S1b (E6 G31): a prepared biquad whose type 10 half carries a non-zero fourth slot (1) is in deviation form, for a
// pole pair and a zero pair near z = 1 (low corners at high rates), where float coefficients quantise the poles. With
// y = 1 - 1/z the numerator is n0 + n1 y + n2 y^2 and the denominator d0 + d1 y + (1 - d0 - d1) y^2, so
//   type 9 slots (n0, n1, n2):  b0 = n0 + n1 + n2, b1 = -n1 - 2 n2, b2 = n2
//   type 10 slots (d0, d1, 1):  a1 = d1 + 2 d0 - 2, a2 = 1 - d0 - d1
// all evaluated in double from the float slots; n0, n1, d0 and d1 are small and keep full relative precision. A zero
// fourth slot is the original form (b0, b1, b2 and a1, a2 stored directly), so existing callers are unchanged.
// `next` is the section after p (the type 10 half of a type 9), or null at the end of the stage.
bool designPeqSection(const float *p, const float *next, double rate, double out[5]) {
    const uint32_t type = static_cast<uint32_t>(p[0]);
    if (type <= 8 || (type >= 11 && type <= 24)) return designEqSection(type, rate, p[1], p[2], p[3], out);
    if (!std::isfinite(p[1]) || !std::isfinite(p[2]) || !std::isfinite(p[3])) return false;
    if (type == 9) {
        if (next != nullptr && next[3] == 1.0f) {
            const double n0 = p[1], n1 = p[2], n2 = p[3];
            out[0] = n0 + n1 + n2; out[1] = -n1 - 2.0 * n2; out[2] = n2;
        } else {
            out[0] = p[1]; out[1] = p[2]; out[2] = p[3];
        }
        out[3] = 0.0; out[4] = 0.0;
    } else {
        // The denominator must be strictly stable (inside the stability triangle), or a hostile snapshot could build a
        // runaway recursion.
        if (p[3] != 0.0f && p[3] != 1.0f) return false;  // the form slot is 0 (coefficients) or 1 (deviation form)
        double a1 = p[1], a2 = p[2];
        if (p[3] == 1.0f) {
            const double d0 = p[1], d1 = p[2];
            a2 = 1.0 - d0 - d1;
            a1 = d1 + 2.0 * d0 - 2.0;
        }
        if (!(std::fabs(a2) < 1.0 && std::fabs(a1) < 1.0 + a2)) return false;
        out[0] = 1.0; out[1] = 0.0; out[2] = 0.0; out[3] = a1; out[4] = a2;
    }
    return true;
}

bool paramsFinite(const n60_stage_desc &s) {
    for (uint32_t i = 0; i < s.paramCount; ++i) {
        if (!std::isfinite(s.params[i])) return false;
    }
    return true;
}

uint32_t laneCountFor(const n60_stage_desc &s, uint32_t outCh) {
    if (s.laneMask != 0) return static_cast<uint32_t>(std::popcount(s.laneMask));
    return s.laneA == N60_LANE_ALL ? outCh : 1u;
}

// Position of a kind in the processing order (the numeric values predate ABI v3 and are
// kept for compatibility; the new kinds slot in by rank).
uint32_t rankBase(uint32_t kind) {
    switch (kind) {
        case N60_STAGE_SANITISE: return 1;
        case N60_STAGE_METER_IN: return 2;
        case N60_STAGE_GAIN: return 3;
        case N60_STAGE_DENOISER: return 4;
        case N60_STAGE_MS_ENCODE: return 5;
        case N60_STAGE_PEQ: return 6;
        case N60_STAGE_DYN_EQ: return 7;
        case N60_STAGE_MS_DECODE: return 8;
        case N60_STAGE_FIR: return 9;
        case N60_STAGE_COMPRESSOR: return 10;
        case N60_STAGE_EXPANDER: return 11;
        case N60_STAGE_METER_OUT: return 12;
        case N60_STAGE_BASS_MGMT: return 13;
        case N60_STAGE_STEREO_CROSSOVER: return 13;
        case N60_STAGE_ROOM_FIR: return 14;
        case N60_STAGE_ROOM_FIR_TWO_BAND: return 14;
        case N60_STAGE_SPEAKER_IR: return 15;
        case N60_STAGE_AMBIENT: return 16;
        case N60_STAGE_CORE_DYNAMICS: return 17;
        case N60_STAGE_CROSSFEED: return 19;
        case N60_STAGE_CROSSTALK: return 20;
        case N60_STAGE_OUTPUT_GAIN: return 21;
        case N60_STAGE_HEADPHONE: return 22;
        case N60_STAGE_PAUSE_GATE: return 23;
        case N60_STAGE_DELAY: return 24;
        case N60_STAGE_FRAC_DELAY: return 24;
        case N60_STAGE_ANC_GUARD: return 25;
        case N60_STAGE_ANC_INJECT: return 26;
        case N60_STAGE_PROTECTION: return 27;
        case N60_STAGE_MUTE: return 28;
        case N60_STAGE_ANC_CAPTURE: return 29;
        case N60_STAGE_FINAL_SANITISE: return 30;
        case N60_STAGE_FINAL_METER: return 31;
        default: return 0;
    }
}

// Ranks are scaled by ten so a stage can sit between two older kinds (BINAURAL, 17.5: after
// CORE_DYNAMICS and before CROSSFEED).
uint32_t rankOf(uint32_t kind) {
    if (isRetiredStageKind(kind)) return 0;             // E23 S9 (G113): a retired number is refused, whatever claims it
    if (kind == N60_STAGE_BINAURAL) return 175;
    if (kind == N60_STAGE_EXTERNAL) return 125;
    if (kind == N60_STAGE_LANE_DELAY) return 126;       // ABI v28: after EXTERNAL, before BASS_MGMT (130); runs as DELAY
    if (kind == N60_STAGE_GENERATOR) return 35;
    if (kind == N60_STAGE_UPMIX) return 25;             // ABI v60 (E14 S2): after METER_IN (20), before GAIN (30)
    if (kind == N60_STAGE_CLEANUP) return 37;           // ABI v22: after the generator, before the denoiser (rank 40)
    if (kind == N60_STAGE_IMAGE) return 96;             // ABI v23: after the EQ tap, before the de-esser and the compressor
    if (kind == N60_STAGE_LOUDNESS) return 97;          // ABI v24: after IMAGE, before the de-esser
    if (kind == N60_STAGE_DYN_RESTORE_HPR) return 112;  // ABI v64 (E38 S18): after the expander (110), before ANALYSER_TAP_DYN (115)
    if (kind == N60_STAGE_MULTIBAND) return 99;         // ABI v25: after the de-esser, before the compressor (100)
    if (kind == N60_STAGE_DEESS) return 98;             // ABI v23: after IMAGE (and the S12c loudness slot at 97), before the compressor (100)
    if (kind == N60_STAGE_ANALYSER_TAP_EQ) return 95;   // ABI v21: after FIR, before the compressor
    if (kind == N60_STAGE_ANALYSER_TAP_DYN) return 115; // ABI v21: after the expander, before METER_OUT
    if (kind == N60_STAGE_MIMO) return 135;             // ABI v33: after BASS_MGMT (130), before ROOM_FIR (140)
    if (kind == N60_STAGE_SOURCE_DELAY || kind == N60_STAGE_SOURCE_FRAC_DELAY) return 234;  // ABI v73: before ROUTE (235)
    if (kind == N60_STAGE_ROUTE) return 235;
    if (kind == N60_STAGE_DITHER) return 305;           // ABI v52: after FINAL_SANITISE (300), before FINAL_METER (310)
    if (kind == N60_STAGE_THERMAL_LIMIT) return 265;   // ABI v49: after ANC_INJECT (260), before PROTECTION (270)
    if (kind == N60_STAGE_MIMO_ROUTED) return 236;      // ABI v40: after ROUTE, before XOVER
    if (kind == N60_STAGE_XOVER) return 237;
    if (kind == N60_STAGE_DRIVER_FIR || kind == N60_STAGE_DRIVER_FIR_TWO_BAND) return 238;
    return rankBase(kind) * 10;
}

// Kinds that reuse another stage's implementation run as that canonical kind; only the
// rank (position in the chain) differs.
uint32_t canonKind(uint32_t kind) {
    switch (kind) {
        case N60_STAGE_LANE_DELAY:
        case N60_STAGE_SOURCE_DELAY: return N60_STAGE_DELAY;
        case N60_STAGE_SOURCE_FRAC_DELAY: return N60_STAGE_FRAC_DELAY;
        case N60_STAGE_PROBE_FEED: return N60_STAGE_GENERATOR;  // ABI v51: runs as the generator; rank comes from the next stage
        case N60_STAGE_ROOM_FIR:
        case N60_STAGE_SPEAKER_IR:
        case N60_STAGE_DRIVER_FIR: return N60_STAGE_FIR;
        case N60_STAGE_DRIVER_FIR_TWO_BAND: return N60_STAGE_ROOM_FIR_TWO_BAND;
        case N60_STAGE_CORE_DYNAMICS: return N60_STAGE_COMPRESSOR;
        case N60_STAGE_OUTPUT_GAIN: return N60_STAGE_GAIN;
        case N60_STAGE_FINAL_SANITISE: return N60_STAGE_SANITISE;
        case N60_STAGE_FINAL_METER: return N60_STAGE_METER_OUT;
        default: return kind;
    }
}

// Per-stage state size in bytes for one lane.
size_t stateStrideFor(const n60_stage_desc &s, double rate, uint32_t firScheme) {
    switch (s.kind) {
        case N60_STAGE_METER_IN:
        case N60_STAGE_METER_OUT: return sizeof(MeterLane);
        case N60_STAGE_GAIN: return sizeof(GainLane);
        case N60_STAGE_PEQ: return sizeof(PeqLane);
        case N60_STAGE_DELAY:
            return alignUp(sizeof(DelayLane) + (size_t(s.capacityFrames) + 1) * sizeof(float));
        default: {
            size_t lane = 0, shared = 0;
            if (isDspKind(s.kind)) dspSizes(s, firScheme, lane, shared);
            else if (isSystemKind(s.kind)) systemSizes(s, rate, 0, lane, shared);
            else if (isMatrixKind(s.kind)) matrixSizes(s, rate, lane, shared);
            else if (isGeneratorKind(s.kind)) generatorSizes(s, rate, lane, shared);
            else if (isCleanupKind(s.kind)) cleanupSizes(s, rate, lane, shared);
            else if (isImageKind(s.kind)) imageSizes(s, rate, lane, shared);
            else if (isLoudnessKind(s.kind)) loudnessSizes(s, rate, lane, shared);
            else if (isMultibandKind(s.kind)) multibandSizes(s, rate, lane, shared);
            else if (isRestoreKind(s.kind)) restoreSizes(s, rate, lane, shared);
            else if (isRouteKind(s.kind)) routeSizes(s, lane, shared);
            else if (isMimoKind(s.kind)) mimoSizes(s, lane, shared);
            return lane;
        }
    }
}

size_t sharedBytesFor(const n60_stage_desc &s, double rate, uint32_t firScheme, uint32_t outCh) {
    size_t lane = 0, shared = 0;
    if (isDspKind(s.kind)) dspSizes(s, firScheme, lane, shared);
    else if (isSystemKind(s.kind)) systemSizes(s, rate, outCh, lane, shared);
    else if (isMatrixKind(s.kind)) matrixSizes(s, rate, lane, shared);
    else if (isGeneratorKind(s.kind)) generatorSizes(s, rate, lane, shared);
    else if (isCleanupKind(s.kind)) cleanupSizes(s, rate, lane, shared);
    else if (isImageKind(s.kind)) imageSizes(s, rate, lane, shared);
    else if (isLoudnessKind(s.kind)) loudnessSizes(s, rate, lane, shared);
    else if (isMultibandKind(s.kind)) multibandSizes(s, rate, lane, shared);
    else if (isRestoreKind(s.kind)) restoreSizes(s, rate, lane, shared);
    else if (isRouteKind(s.kind)) routeSizes(s, lane, shared);
    else if (isMimoKind(s.kind)) mimoSizes(s, lane, shared);
    return shared;
}

}  // namespace

n60_status validateDesc(const n60_graph_desc &d) {
    if (d.abiVersion != N60_GRAPH_ABI_VERSION || d.structSize != sizeof(n60_graph_desc)) {
        return N60_STATUS_ABI_MISMATCH;
    }
    if (!std::isfinite(d.sampleRate) || d.sampleRate < N60_GRAPH_MIN_SAMPLE_RATE ||
        d.sampleRate > N60_GRAPH_MAX_SAMPLE_RATE) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    auto validChannels = [](uint32_t n) { return n >= 1 && n <= N60_GRAPH_MAX_CHANNELS; };
    if (d.maxBlockFrames < 1 || d.maxBlockFrames > N60_GRAPH_MAX_BLOCK_FRAMES || !validChannels(d.inputChannels) ||
        !validChannels(d.outputChannels) || d.reserved != 0 || d.reserved2 != 0 || d.reserved3 != 0 || d.firScheme > 1) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    if ((d.parkFftSize != 0 && d.parkFftSize != 1024 && d.parkFftSize != 2048 && d.parkFftSize != 4096) ||
        d.parkCommand > 2 || d.parkRevision > 16777216u) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    if (d.stageCount > N60_GRAPH_MAX_STAGES || (d.stageCount > 0 && d.stages == nullptr)) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    uint32_t lastRank = 0;
    size_t total = 0;
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        n60_stage_desc s = d.stages[i];
        if (s.structSize != sizeof(n60_stage_desc)) return N60_STATUS_ABI_MISMATCH;
        const bool feed = s.kind == N60_STAGE_PROBE_FEED;  // ABI v51: takes the rank of the MIMO stage after it
        uint32_t rank = rankOf(s.kind);
        if (feed) {
            if (i + 1 >= d.stageCount) return N60_STATUS_BAD_ARGUMENT;
            rank = rankOf(d.stages[i + 1].kind);
            for (uint32_t j = 0; j < i; ++j) {
                if (d.stages[j].kind == N60_STAGE_PROBE_FEED) return N60_STATUS_BAD_ARGUMENT;
            }
        }
        s.kind = canonKind(s.kind);
        if (rank == 0 || rank < lastRank) return N60_STATUS_BAD_ARGUMENT;
        // ABI v54 (E23 S7a): the stage flags. N60_STAGE_FLAG_SHED only on a sheddable kind (the description's kind).
        if ((s.flags & ~N60_STAGE_FLAG_SHED) != 0 || ((s.flags & N60_STAGE_FLAG_SHED) != 0 && !shedKindSheddable(d.stages[i].kind))) {
            return N60_STATUS_BAD_ARGUMENT;
        }
        lastRank = rank;
        for (uint32_t j = 0; j < i; ++j) {
            if (d.stages[j].stageId == s.stageId) return N60_STATUS_BAD_ARGUMENT;
        }
        if (s.paramCount > 0 && s.params == nullptr) return N60_STATUS_BAD_ARGUMENT;
        if (!paramsFinite(s)) return N60_STATUS_BAD_ARGUMENT;
        if (s.kind == N60_STAGE_EXTERNAL) {  // ABI v13: one host callback per graph
            for (uint32_t j = 0; j < i; ++j) {
                if (d.stages[j].kind == N60_STAGE_EXTERNAL) return N60_STATUS_BAD_ARGUMENT;
            }
        }
        const bool isMS = s.kind == N60_STAGE_MS_ENCODE || s.kind == N60_STAGE_MS_DECODE;
        if (isSystemKind(s.kind)) {
            const n60_status v = validateSystemStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isDspKind(s.kind)) {
            const n60_status v = validateDspStage(s, d.sampleRate, d.outputChannels, d.firScheme);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isMatrixKind(s.kind)) {
            const n60_status v = validateMatrixStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) +
                     size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isGeneratorKind(s.kind)) {
            const n60_status v = feed ? validateProbeFeed(s, d.stages[i + 1], d.sampleRate, d.outputChannels)
                                      : validateGeneratorStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isCleanupKind(s.kind)) {
            const n60_status v = validateCleanupStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) +
                     size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isImageKind(s.kind)) {
            const n60_status v = validateImageStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) +
                     size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isLoudnessKind(s.kind)) {
            const n60_status v = validateLoudnessStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) +
                     size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isMultibandKind(s.kind)) {
            const n60_status v = validateMultibandStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) +
                     size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isRestoreKind(s.kind)) {
            const n60_status v = validateRestoreStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) + size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isMimoKind(s.kind)) {
            const n60_status v = validateMimoStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) +
                     size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (isRouteKind(s.kind)) {
            const n60_status v = validateRouteStage(s, d.sampleRate, d.outputChannels);
            if (v != N60_STATUS_OK) return v;
            total += (stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels)) + sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels) +
                     size_t(s.paramCount) * sizeof(float);
            if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
            continue;
        }
        if (s.laneMask != 0) return N60_STATUS_BAD_ARGUMENT;
        if (isMS) {
            if (s.laneA >= d.outputChannels || s.laneB >= d.outputChannels || s.laneA == s.laneB) {
                return N60_STATUS_BAD_ARGUMENT;
            }
        } else if (s.laneA != N60_LANE_ALL && s.laneA >= d.outputChannels) {
            return N60_STATUS_BAD_ARGUMENT;
        }
        if (s.kind != N60_STAGE_DELAY && s.capacityFrames != 0) return N60_STATUS_BAD_ARGUMENT;
        switch (s.kind) {
            case N60_STAGE_GAIN:
                if (s.paramCount != 1 || !(s.params[0] >= -10000.0f) || s.params[0] > 10000.0f) return N60_STATUS_BAD_ARGUMENT;  // ABI v19: a negative gain inverts polarity
                break;
            case N60_STAGE_DELAY:
                if (s.paramCount != 1 || s.capacityFrames > N60_GRAPH_MAX_DELAY_FRAMES || s.params[0] < 0.0f ||
                    s.params[0] > static_cast<float>(s.capacityFrames)) {
                    return N60_STATUS_BAD_ARGUMENT;
                }
                break;
            case N60_STAGE_PEQ: {
                if (s.paramCount == 0 || s.paramCount % 4 != 0 || s.paramCount / 4 > N60_PEQ_MAX_SECTIONS) {
                    return N60_STATUS_BAD_ARGUMENT;
                }
                for (uint32_t k = 0; k < s.paramCount / 4; ++k) {
                    const float *p = s.params + 4 * k;
                    double c[5];
                    if (!(p[0] >= 0.0f && p[0] <= 24.0f && p[0] != 15.0f) || p[0] != std::floor(p[0]) ||
                        !designPeqSection(p, k + 1 < s.paramCount / 4 ? p + 4 : nullptr, d.sampleRate, c)) {
                        return N60_STATUS_BAD_ARGUMENT;
                    }
                    // A type 9 numerator is followed by its type 10 denominator, and a type 10 follows a type 9.
                    const bool numerator = p[0] == 9.0f;
                    const bool followed = k + 1 < s.paramCount / 4 && p[4] == 10.0f;
                    const bool preceded = k > 0 && p[-4] == 9.0f;
                    if (numerator != followed || (p[0] == 10.0f) != preceded) return N60_STATUS_BAD_ARGUMENT;
                }
                break;
            }
            case N60_STAGE_METER_IN:  // ABI v44: no params, or [0] detect and [1] generation
                if (s.paramCount != 0 && s.paramCount != 2) return N60_STATUS_BAD_ARGUMENT;
                if (s.paramCount == 2 && (validateInputOversParams(s.params) != N60_STATUS_OK)) return N60_STATUS_BAD_ARGUMENT;
                break;
            default:
                if (s.paramCount != 0) return N60_STATUS_BAD_ARGUMENT;
                break;
        }
        total += stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels);
        if (total > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
    }
    // Every M/S decode must undo exactly one earlier encode on the same lane pair.
    bool used[N60_GRAPH_MAX_STAGES] = {};
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        if (d.stages[i].kind != N60_STAGE_MS_DECODE) continue;
        bool matched = false;
        for (uint32_t j = 0; j < i && !matched; ++j) {
            const n60_stage_desc &e = d.stages[j];
            if (e.kind == N60_STAGE_MS_ENCODE && !used[j] && e.laneA == d.stages[i].laneA &&
                e.laneB == d.stages[i].laneB) {
                used[j] = true;
                matched = true;
            }
        }
        if (!matched) return N60_STATUS_BAD_ARGUMENT;
    }
    for (uint32_t j = 0; j < d.stageCount; ++j) {
        if (d.stages[j].kind == N60_STAGE_MS_ENCODE && !used[j]) return N60_STATUS_BAD_ARGUMENT;
    }
    return N60_STATUS_OK;
}

namespace {
// Arena layout of one description (pass 1 of buildSnapshot): offsets only, nothing allocated.
struct StagePlan { size_t params, state, coef, shared, end, shed; };
struct ArenaPlan {
    size_t tableOff = 0, shedScratchOff = 0, total = 0;
    StagePlan stage[N60_GRAPH_MAX_STAGES];
};

// Lays out the arena of a validated description. OUT_OF_MEMORY when it would exceed kMaxArenaBytes.
n60_status layoutArena(const n60_graph_desc &d, ArenaPlan &a) {
    size_t off = alignUp(sizeof(SnapHeader));
    a.tableOff = off;
    off += alignUp(sizeof(StageRec) * d.stageCount);
    StagePlan *plan = a.stage;
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        n60_stage_desc s = d.stages[i];
        s.kind = canonKind(s.kind);
        plan[i].params = off;
        off += alignUp(sizeof(float) * s.paramCount);
        plan[i].state = off;
        off += alignUp(stateStrideFor(s, d.sampleRate, d.firScheme) * laneCountFor(s, d.outputChannels));
        plan[i].coef = off;
        if (s.kind == N60_STAGE_PEQ) off += alignUp(sizeof(PeqSec) * (s.paramCount / kPeqParamsPerSection));
        plan[i].shared = off;
        off += alignUp(sharedBytesFor(s, d.sampleRate, d.firScheme, d.outputChannels));
        plan[i].end = off;
        if (off > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
    }
    // ABI v54 (E23 S7a): the shed regions of the sheddable stages and one block of input per lane for a stage in transition,
    // after every stage (so the stage blocks keep their layout; upstreamBytes reads a shared extent as the gap to the next stage).
    size_t shedScratch = 0;
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        const size_t region = shedRegionBytes(d.stages[i], d.outputChannels, plan[i].end - plan[i].state);
        plan[i].shed = region != 0 ? off : 0;
        off += region;
        shedScratch = std::max(shedScratch, shedScratchBytes(d.stages[i], d.outputChannels, d.maxBlockFrames));
        if (off > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
    }
    a.shedScratchOff = shedScratch != 0 ? off : 0;
    off += shedScratch;
    if (off > kMaxArenaBytes) return N60_STATUS_OUT_OF_MEMORY;
    a.total = off;
    return N60_STATUS_OK;
}
}  // namespace

n60_status checkDesc(const n60_graph_desc &d) {
    const n60_status valid = validateDesc(d);
    if (valid != N60_STATUS_OK) return valid;
    ArenaPlan a;  // about 12 KB of stack, as buildSnapshot's own plan
    return layoutArena(d, a);
}

n60_status buildSnapshot(const n60_graph_desc &d, uint32_t epoch, SnapHeader **out) {
    *out = nullptr;
    const n60_status valid = validateDesc(d);
    if (valid != N60_STATUS_OK) return valid;

    // Pass 1: lay out the arena.
    ArenaPlan arena;
    const n60_status laid = layoutArena(d, arena);
    if (laid != N60_STATUS_OK) return laid;
    const StagePlan *plan = arena.stage;
    const size_t tableOff = arena.tableOff;
    const size_t shedScratchOff = arena.shedScratchOff;
    const size_t off = arena.total;

    // One allocation, aligned to 64 bytes by hand (no aligned-new on the build path).
    uint8_t *raw = new (std::nothrow) uint8_t[off + 64];
    if (raw == nullptr) return N60_STATUS_OUT_OF_MEMORY;
    uint8_t *base = raw + ((64 - (reinterpret_cast<uintptr_t>(raw) & 63)) & 63);
    std::memset(base, 0, off);
    SnapHeader *h = reinterpret_cast<SnapHeader *>(base);
    h->abiVersion = N60_GRAPH_ABI_VERSION;
    h->epoch = epoch;
    h->sampleRate = d.sampleRate;
    h->maxBlockFrames = d.maxBlockFrames;
    h->inputChannels = d.inputChannels;
    h->outputChannels = d.outputChannels;
    h->stageCount = d.stageCount;
    h->stageTableOff = static_cast<uint32_t>(tableOff);
    h->rampFrames = rampFramesFor(d.sampleRate);
    h->rawPad = static_cast<uint32_t>(base - raw);
    h->parkFftSize = d.parkFftSize;
    h->parkRevision = d.parkRevision;
    h->parkCommand = d.parkCommand;
    h->firScheme = d.firScheme;
    h->shedScratchOff = static_cast<uint32_t>(shedScratchOff);

    // Pass 2: fill the stage table, parameters and initial state.
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        n60_stage_desc s = d.stages[i];
        s.kind = canonKind(s.kind);
        StageRec &r = stages(h)[i];
        r.laneMask = s.laneMask;
        r.kind = s.kind;
        r.id = s.stageId;
        r.laneA = s.laneA;
        r.laneB = s.laneB;
        r.laneFirst = s.laneMask != 0 ? static_cast<uint32_t>(std::countr_zero(s.laneMask))
                                     : (s.laneA == N60_LANE_ALL ? 0u : s.laneA);
        r.laneCount = laneCountFor(s, d.outputChannels);
        r.paramCount = s.paramCount;
        r.paramsOff = static_cast<uint32_t>(plan[i].params);
        r.stateOff = static_cast<uint32_t>(plan[i].state);
        r.stateStride = static_cast<uint32_t>(stateStrideFor(s, d.sampleRate, d.firScheme));
        r.capacity = s.capacityFrames;
        r.coefOff = static_cast<uint32_t>(plan[i].coef);
        r.sharedOff = static_cast<uint32_t>(plan[i].shared);
        float *params = paramsOf(h, r);
        for (uint32_t k = 0; k < s.paramCount; ++k) params[k] = s.params[k];
        if (s.kind == N60_STAGE_DELAY) params[0] = std::floor(params[0] + 0.5f);
        r.applied = s.paramCount > 0 ? params[0] : 0.0f;
        for (uint32_t l = 0; l < r.laneCount; ++l) {
            uint8_t *st = laneState(h, r, l);
            switch (s.kind) {
                case N60_STAGE_METER_IN:
                case N60_STAGE_METER_OUT: {
                    MeterLane *m = new (st) MeterLane;
                    m->peakBits.store(0, std::memory_order_relaxed);
                    m->rmsBits.store(0, std::memory_order_relaxed);
                    m->overRange.store(0, std::memory_order_relaxed);
                    m->inputOvers.store(0, std::memory_order_relaxed);
                    m->oversGen = 0;
                    m->oversWasOn = 0;
                    m->over.init();
                    m->overs = HeldCount{};
                    m->heldPeak = 0.0f;
                    m->hold = 0;
                    break;
                }
                case N60_STAGE_GAIN: {
                    GainLane *g = reinterpret_cast<GainLane *>(st);
                    g->cur = g->target = params[0];
                    break;
                }
                case N60_STAGE_DELAY: {
                    DelayLane *dl = reinterpret_cast<DelayLane *>(st);
                    dl->dCur = dl->dNew = static_cast<uint32_t>(params[0]);
                    dl->pending = -1;
                    break;
                }
                default: break;
            }
        }
        if (isDspKind(s.kind)) dspInit(h, r);
        if (isSystemKind(s.kind)) systemInit(h, r);
        if (isMatrixKind(s.kind) && !matrixInit(h, r)) {
            freeSnapshot(h);
            return N60_STATUS_OUT_OF_MEMORY;
        }
        if (isGeneratorKind(s.kind)) generatorInit(h, r);
        if (isCleanupKind(s.kind)) cleanupInit(h, r);
        if (isImageKind(s.kind)) imageInit(h, r);
        if (isLoudnessKind(s.kind)) loudnessInit(h, r);
        if (isMultibandKind(s.kind)) multibandInit(h, r);
        if (isRestoreKind(s.kind)) restoreInit(h, r);
        if (isRouteKind(s.kind)) routeInit(h, r);
        if (isMimoKind(s.kind)) mimoInit(h, r);
        if (s.kind == N60_STAGE_PEQ) {
            PeqSec *sec = reinterpret_cast<PeqSec *>(bytes(h) + r.coefOff);
            for (uint32_t k = 0; k < s.paramCount / 4; ++k) {
                const float *p = s.params + 4 * k;
                designPeqSection(p, k + 1 < s.paramCount / 4 ? p + 4 : nullptr, d.sampleRate, sec[k].cur);
                for (int j = 0; j < 4; ++j) sec[k].seen[j] = p[j];
                if (p[0] == 9.0f) r.preparedMask |= 1u << k;
                if (p[0] == 10.0f) r.preparedMask |= 1u << (16u + k);
                sec[k].form = (p[0] == 9.0f && k + 1 < s.paramCount / 4 && p[7] != 0.0f) ? 1u : 0u;
            }
        }
    }
    // E20 S5 (design note 8): runs of consecutive stages whose lanes are independent become parallel phases. A phase
    // is at most kMaxPhaseStages long; every other stage keeps phase 0 and runs on the calling thread.
    {
        uint32_t phaseId = 0, run = 0;
        h->parallelEnd = 0;
        for (uint32_t i = 0; i < h->stageCount; ++i) {
            StageRec &r = stages(h)[i];
            if (r.kind == N60_STAGE_PEQ && peqParallelWorthIt(r, h->maxBlockFrames)) {
                h->parallelEnd = i + 1;  // E20 R3: PEQ lane pairs may run as jobs (peqParallelWorthIt), so the workers stay awake
                run = 0;
                continue;
            }
            if (r.kind == N60_STAGE_PROTECTION && systemProtectionEligible(h, r)) {
                h->parallelEnd = i + 1;  // E20 S10b: PROTECTION runs its lanes as jobs, so the workers stay awake until it ends
                continue;                // (it is not a phase: the stage carries its own two-step schedule)
            }
            if (!(dspFirParallel(h, r) || systemLaneParallel(r)) || r.laneCount == 0 || r.laneCount > N60_GRAPH_MAX_CHANNELS) {
                run = 0;
                continue;
            }
            if (run == 0 || run >= kMaxPhaseStages) {
                ++phaseId;
                run = 0;
            }
            r.phase = phaseId;
            ++run;
            h->parallelEnd = i + 1;  // G27: workers have nothing left to claim after this stage
        }
    }
    // E23 S7a: every stage is initialised, so each sheddable stage's state at build (its restore point) is final.
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        if (plan[i].shed == 0) continue;
        if (!shedInit(h, stages(h)[i], static_cast<uint32_t>(plan[i].shed), d.stages[i].kind, d.stages[i].flags,
                      static_cast<uint32_t>(plan[i].state), static_cast<uint32_t>(plan[i].end - plan[i].state))) {
            freeSnapshot(h);
            return N60_STATUS_BAD_ARGUMENT;
        }
    }
    idleComputeTails(h);  // E23 S5a: per-stage tail bounds and the graph tail
    *out = h;
    return N60_STATUS_OK;
}

void freeSnapshot(SnapHeader *snap) {
    if (snap == nullptr) return;
    uint8_t *raw = bytes(snap) - snap->rawPad;
    delete[] raw;
}

const StageRec *findStage(const SnapHeader *snap, uint32_t stageId) {
    const StageRec *table = stages(snap);
    for (uint32_t i = 0; i < snap->stageCount; ++i) {
        if (table[i].id == stageId) return &table[i];
    }
    return nullptr;
}

n60_status validateParam(const SnapHeader *snap, const StageRec &r, uint32_t paramIndex, float value) {
    if (!std::isfinite(value)) return N60_STATUS_BAD_ARGUMENT;
    if (paramIndex == N60_PARAM_SHED) return shedValidate(r, value);  // ABI v54 (E23 S7a): any kind; refused unless sheddable
    switch (r.kind) {
        case N60_STAGE_METER_IN:  // ABI v44: [0] detect (0 or 1), [1] generation (integer 0..16777216)
            if (paramIndex == 0) return (value == 0.0f || value == 1.0f) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
            if (paramIndex == 1) {
                return (value >= 0.0f && value <= 16777216.0f && value == std::floor(value)) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
            }
            return N60_STATUS_BAD_ARGUMENT;
        case N60_STAGE_GAIN:
            return (paramIndex != 0 || value < -10000.0f || value > 10000.0f) ? N60_STATUS_BAD_ARGUMENT : N60_STATUS_OK;  // ABI v19: negative inverts polarity
        case N60_STAGE_DELAY:
            return (paramIndex != 0 || value < 0.0f || value > static_cast<float>(r.capacity))
                       ? N60_STATUS_BAD_ARGUMENT
                       : N60_STATUS_OK;
        case N60_STAGE_PEQ: {
            // Every section parameter is live. Ranges are chosen so that any combination of valid
            // values designs successfully (the realtime thread designs; it cannot report failure).
            if (paramIndex >= r.paramCount) return N60_STATUS_BAD_ARGUMENT;
            const double v = value;
            // preparedMask is never written after the build (the FIR carry copies PeqSec, not StageRec), so this read is race-free.
            const uint32_t section = paramIndex / 4;
            const uint32_t prepared = (r.preparedMask >> section) & 1u ? 9u : (r.preparedMask >> (16u + section)) & 1u ? 10u : 0u;
            // A section cannot become or stop being half of a prepared biquad live: publish instead.
            if (paramIndex % 4 == 0 && (prepared != 0 || v == 9.0 || v == 10.0)) return N60_STATUS_UNSUPPORTED;
            // E33 G124: the slots of a prepared biquad are coefficients, not Hz, dB and Q (finite is checked above).
            // The designer refuses an unstable denominator, and the old design then stays.
            if (prepared != 0) return (prepared == 10 && paramIndex % 4 == 3 && v != 0.0 && v != 1.0) ? N60_STATUS_BAD_ARGUMENT : N60_STATUS_OK;
            switch (paramIndex % 4) {
                case 0: // 0..7, the first-order types 11..14 and the matched types 16..20, 23 and 24 (15, 21, 22 unused)
                    return (v == std::floor(v) && ((v >= 0.0 && v <= 7.0) || (v >= 11.0 && v <= 14.0)
                                                   || (v >= 16.0 && v <= 24.0 && v != 21.0 && v != 22.0)))
                               ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
                case 1: return (v > 0.0 && v < snap->sampleRate * 0.5) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
                case 2: return (v >= -24.0 && v <= 24.0) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
                default: return (v >= 0.01 && v <= 1000.0) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
            }
        }
        default:
            if (isSystemKind(r.kind)) return validateSystemParam(snap, r, paramIndex, value);
            if (isMatrixKind(r.kind)) return validateMatrixParam(snap, r, paramIndex, value);
            if (isGeneratorKind(r.kind)) return validateGeneratorParam(snap, r, paramIndex, value);
            if (isCleanupKind(r.kind)) return validateCleanupParam(snap, r, paramIndex, value);
            if (isImageKind(r.kind)) return validateImageParam(snap, r, paramIndex, value);
            if (isLoudnessKind(r.kind)) return validateLoudnessParam(snap, r, paramIndex, value);
            if (isMultibandKind(r.kind)) return validateMultibandParam(snap, r, paramIndex, value);
            if (isRestoreKind(r.kind)) return validateRestoreParam(snap, r, paramIndex, value);
            if (isRouteKind(r.kind)) return validateRouteParam(snap, r, paramIndex, value);
            if (isMimoKind(r.kind)) return validateMimoParam(snap, r, paramIndex, value);
            return isDspKind(r.kind) ? validateDspParam(snap, r, paramIndex, value) : N60_STATUS_UNSUPPORTED;
    }
}

bool applyParam(SnapHeader *snap, uint32_t stageId, uint32_t paramIndex, float value, bool *latencyMayChange) N60_RT_NONBLOCKING {
    StageRec *table = stages(snap);
    for (uint32_t i = 0; i < snap->stageCount; ++i) {
        StageRec &r = table[i];
        if (r.id != stageId) continue;
        if (validateParam(snap, r, paramIndex, value) != N60_STATUS_OK) return false;
        if (paramIndex == N60_PARAM_SHED) {  // E23 S7a: a state switch, not a parameter; the latency never changes
            shedApply(snap, r, value != 0.0f);
            r.tailDirty = 1;  // the idle tail follows the shed state, and an applied record wakes an idle graph
            return true;
        }
        float *params = paramsOf(snap, r);
        params[paramIndex] = r.kind == N60_STAGE_DELAY ? std::floor(value + 0.5f) : value;
        r.tailDirty = 1;  // E23 S5c: idleRefreshTails re-derives this stage's idle tail only
        // Only DELAY targets and protection look-ahead/oversampling feed the reported latency
        // (protection's latency inputs are not live, so DELAY is the only kind that changes it).
        if (latencyMayChange != nullptr && r.kind == N60_STAGE_DELAY) *latencyMayChange = true;
        return true;
    }
    return false;
}

// ABI v57 (E31 S1): the one per-stage latency rule. The frames stage `r` adds to each lane it writes; for a matrix stage,
// what its ear lanes add after they take the worst source lane. n60_graph_describe_latency reports the same values.
uint32_t stageAddedLatency(const SnapHeader *snap, const StageRec &r) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_DELAY) return static_cast<uint32_t>(reinterpret_cast<const float *>(bytes(snap) + r.paramsOff)[0]);
    if (isDspKind(r.kind)) return dspLatency(snap, r);
    if (isMultibandKind(r.kind)) return multibandLatency(snap, r);
    if (isRestoreKind(r.kind)) return restoreLatency(snap, r);
    if (isSystemKind(r.kind)) return systemLatency(snap, r);
    if (isMimoKind(r.kind)) return mimoLatency(snap, r);
    if (isMatrixKind(r.kind)) return matrixLatency(snap, r);
    return 0;
}

// Adds stage `r` to the per-lane totals. N source lanes of a matrix stage collapse onto two ear lanes: the ears carry the
// worst source latency plus the stage's own, and the other source lanes (cleared by the stage) read 0.
namespace {
void applyStageLatency(const SnapHeader *snap, const StageRec &r, uint32_t *perLane) N60_RT_NONBLOCKING {
    const uint32_t frames = stageAddedLatency(snap, r);
    if (r.kind == N60_STAGE_ROUTE) {  // ABI v73: an output carries the worst latency of the sources summed into it
        const float *p = reinterpret_cast<const float *>(bytes(snap) + r.paramsOff);
        uint32_t before[N60_GRAPH_MAX_CHANNELS];  // a destination may also be a source
        for (uint32_t l = 0; l < N60_GRAPH_MAX_CHANNELS; ++l) before[l] = perLane[l];
        uint64_t sources = 0;
        for (uint32_t d = 0; d < r.laneCount; ++d) {
            uint32_t worstSrc = 0;
            for (uint32_t e = 0; e < N60_ROUTE_MAX_ENTRIES; ++e) {
                const float source = p[N60_ROUTE_PARAMS_PER_DEST * d + 2 * e];
                if (source < 0.0f) continue;
                const uint32_t lane = static_cast<uint32_t>(source);
                sources |= uint64_t{1} << lane;
                worstSrc = std::max(worstSrc, before[lane]);
            }
            perLane[laneOf(r, d)] = worstSrc + frames;
        }
        for (uint32_t d = 0; d < r.laneCount; ++d) sources &= ~(uint64_t{1} << laneOf(r, d));
        for (uint32_t l = 0; l < N60_GRAPH_MAX_CHANNELS; ++l) {
            if ((sources >> l) & 1u) perLane[l] = 0;  // a source-only lane is cleared by the stage
        }
        return;
    }
    if (isMatrixKind(r.kind)) {
        uint32_t worstSrc = 0;
        for (uint32_t l = 0; l < r.laneCount; ++l) worstSrc = std::max(worstSrc, perLane[laneOf(r, l)]);
        for (uint32_t l = 0; l < r.laneCount; ++l) perLane[laneOf(r, l)] = 0;
        perLane[r.laneA] = perLane[r.laneB] = worstSrc + frames;
        return;
    }
    if (frames == 0) return;
    if (systemLatencyAllLanes(snap, r)) {  // ABI v61: BASS_MGMT phase modes delay every output lane
        for (uint32_t l = 0; l < snap->outputChannels; ++l) perLane[l] += frames;
        return;
    }
    for (uint32_t l = 0; l < r.laneCount; ++l) perLane[laneOf(r, l)] += frames;
}
}  // namespace

// Frames of latency each lane has accumulated through the stages before `upTo` (stage count for the whole chain).
void snapshotLaneLatency(const SnapHeader *snap, uint32_t upTo, uint32_t *perLane) N60_RT_NONBLOCKING {
    for (uint32_t l = 0; l < N60_GRAPH_MAX_CHANNELS; ++l) perLane[l] = 0;
    const StageRec *table = stages(snap);
    for (uint32_t i = 0; i < snap->stageCount && i < upTo; ++i) applyStageLatency(snap, table[i], perLane);
}

// ABI v57 (E31 S1), control or worker thread: n60_graph_describe_latency over a built snapshot. `out` and `pathFrames` may
// be null; `kinds` holds the described (not canonical) kind of each stage.
void describeSnapshotLatency(const SnapHeader *snap, const uint32_t *kinds, n60_stage_latency *out, uint32_t *pathFrames,
                             n60_latency_report *report) {
    uint32_t perLane[N60_GRAPH_MAX_CHANNELS];
    for (uint32_t l = 0; l < N60_GRAPH_MAX_CHANNELS; ++l) perLane[l] = 0;
    const StageRec *table = stages(snap);
    const uint32_t outCh = snap->outputChannels;
    for (uint32_t i = 0; i < snap->stageCount; ++i) {
        const StageRec &r = table[i];
        applyStageLatency(snap, r, perLane);
        if (out != nullptr) {
            n60_stage_latency &e = out[i];
            e.stageId = r.id;
            e.kind = kinds[i];
            e.frames = stageAddedLatency(snap, r);
            const float *p = reinterpret_cast<const float *>(bytes(snap) + r.paramsOff);
            // r.kind is canonical: DRIVER_FIR_TWO_BAND is built as ROOM_FIR_TWO_BAND, so this covers both two-band kinds.
            e.rateDivisor = (r.kind == N60_STAGE_ROOM_FIR_TWO_BAND || isMimoKind(r.kind)) && r.paramCount > 0
                                ? std::max(1u, static_cast<uint32_t>(p[0]))
                                : 1u;
            uint64_t mask = 0;
            if (isMatrixKind(r.kind)) {
                mask = (uint64_t{1} << r.laneA) | (uint64_t{1} << r.laneB);
            } else if (systemLatencyAllLanes(snap, r)) {
                for (uint32_t l = 0; l < outCh; ++l) mask |= uint64_t{1} << l;
            } else {
                for (uint32_t l = 0; l < r.laneCount; ++l) mask |= uint64_t{1} << laneOf(r, l);
            }
            e.laneMask = mask;
        }
        if (pathFrames != nullptr) {
            for (uint32_t l = 0; l < outCh; ++l) pathFrames[static_cast<size_t>(i) * outCh + l] = perLane[l];
        }
    }
    report->stageCount = snap->stageCount;
    report->outputChannels = outCh;
    uint32_t worst = 0;
    for (uint32_t l = 0; l < N60_GRAPH_MAX_CHANNELS; ++l) {
        report->laneFrames[l] = l < outCh ? perLane[l] : 0u;
        if (l < outCh) worst = std::max(worst, perLane[l]);
    }
    report->maxFrames = worst;
}

uint32_t snapshotLatency(const SnapHeader *snap) N60_RT_NONBLOCKING {
    uint32_t perLane[N60_GRAPH_MAX_CHANNELS];
    snapshotLaneLatency(snap, snap->stageCount, perLane);
    uint32_t worst = 0;
    for (uint32_t l = 0; l < snap->outputChannels; ++l) worst = std::max(worst, perLane[l]);
    return worst;
}

namespace {

MeterLane *meterLane(SnapHeader *snap, uint32_t stageId, uint32_t lane, const StageRec *&r) {
    r = findStage(snap, stageId);
    if (r == nullptr || (r->kind != N60_STAGE_METER_IN && r->kind != N60_STAGE_METER_OUT) ||
        lane < r->laneFirst || lane >= r->laneFirst + r->laneCount) {
        return nullptr;
    }
    return reinterpret_cast<MeterLane *>(laneState(snap, *r, lane - r->laneFirst));
}

// The same lane of the graph being heard while `snap` replaces it, or null.
MeterLane *heardMeterLane(SnapHeader *live, SnapHeader *snap, const StageRec &like, uint32_t lane) {
    if (live == nullptr || live == snap) return nullptr;
    const StageRec *r = nullptr;
    MeterLane *m = meterLane(live, like.id, lane, r);
    return m != nullptr && r->kind == like.kind ? m : nullptr;
}

}  // namespace

bool readOverRange(SnapHeader *live, SnapHeader *snap, uint32_t stageId, uint32_t lane, uint64_t *count) {
    const StageRec *r = nullptr;
    MeterLane *m = meterLane(snap, stageId, lane, r);
    if (m == nullptr) return false;
    MeterLane *heard = heardMeterLane(live, snap, *r, lane);
    const uint64_t before = heard != nullptr ? heard->overRange.exchange(0, std::memory_order_acquire) : 0;
    *count = before + m->overRange.exchange(0, std::memory_order_relaxed);
    return true;
}

bool readInputOvers(SnapHeader *snap, uint32_t stageId, uint32_t lane, uint64_t *count) {
    const StageRec *r = findStage(snap, stageId);
    if (r == nullptr || r->kind != N60_STAGE_METER_IN || r->paramCount < 2 || lane < r->laneFirst ||
        lane >= r->laneFirst + r->laneCount) {
        return false;
    }
    const MeterLane *m = reinterpret_cast<const MeterLane *>(laneState(snap, *r, lane - r->laneFirst));
    *count = m->inputOvers.load(std::memory_order_relaxed);
    return true;
}

// Realtime thread, at adopt: the input-over totals and the generation of `to` continue from `from`'s (same stage id and
// lane). A bounded copy of one counter per lane; returns the bytes copied.
uint64_t carryInputOvers(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING {
    if (from == nullptr || to == nullptr) return 0;
    uint64_t bytes = 0;
    const StageRec *src = stages(from);
    StageRec *dst = stages(to);
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        if (dst[i].kind != N60_STAGE_METER_IN || dst[i].paramCount < 2) continue;
        for (uint32_t j = 0; j < from->stageCount; ++j) {
            if (src[j].kind != N60_STAGE_METER_IN || src[j].id != dst[i].id || src[j].paramCount < 2) continue;
            for (uint32_t l = 0; l < dst[i].laneCount; ++l) {
                if (dst[i].laneFirst + l < src[j].laneFirst || dst[i].laneFirst + l >= src[j].laneFirst + src[j].laneCount) continue;
                const MeterLane *a = reinterpret_cast<const MeterLane *>(laneState(from, src[j], dst[i].laneFirst + l - src[j].laneFirst));
                MeterLane *b = reinterpret_cast<MeterLane *>(laneState(to, dst[i], l));
                b->inputOvers.store(a->inputOvers.load(std::memory_order_relaxed), std::memory_order_relaxed);
                b->oversGen = a->oversGen;
                bytes += sizeof(uint64_t) + sizeof(uint32_t);
            }
            break;
        }
    }
    return bytes;
}

namespace {

const StageRec *sameStage(const SnapHeader *h, const StageRec &like) N60_RT_NONBLOCKING {
    const StageRec *t = stages(h);
    for (uint32_t j = 0; j < h->stageCount; ++j) {
        if (t[j].id == like.id && t[j].kind == like.kind) return &t[j];
    }
    return nullptr;
}

}  // namespace

namespace {

bool isMeter(const StageRec &r) { return r.kind == N60_STAGE_METER_IN || r.kind == N60_STAGE_METER_OUT; }
bool keepsReadings(const StageRec &r) { return isMeter(r) || r.kind == N60_STAGE_PROTECTION; }

MeterLane *meterAt(SnapHeader *h, const StageRec *r, uint32_t lane) N60_RT_NONBLOCKING {
    if (r == nullptr || lane < r->laneFirst || lane >= r->laneFirst + r->laneCount) return nullptr;
    return reinterpret_cast<MeterLane *>(laneState(h, *r, lane - r->laneFirst));
}

void commitMeter(MeterLane &to, MeterLane *other, bool otherHeard, uint64_t played, uint32_t frames) N60_RT_NONBLOCKING {
    float peak = to.heldPeak;
    if (other != nullptr && otherHeard) peak = std::max(peak, other->heldPeak);
    to.heldPeak = 0.0f;
    if (other != nullptr) other->heldPeak = 0.0f;
    atomicMaxFloat(to.peakBits, peak);
    if (other != nullptr) other->overs.miss(to.overs, played, frames);
    const uint64_t fresh = to.overs.take(other != nullptr && otherHeard ? &other->overs : nullptr);
    if (fresh != 0) to.overRange.fetch_add(fresh, std::memory_order_relaxed);
}

void holdReadings(SnapHeader *h, bool hold) N60_RT_NONBLOCKING {
    const StageRec *t = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (t[i].kind == N60_STAGE_PROTECTION) holdProtectionReadings(h, t[i], hold);
        if (!isMeter(t[i])) continue;
        for (uint32_t l = 0; l < t[i].laneCount; ++l) {
            MeterLane &m = *reinterpret_cast<MeterLane *>(laneState(h, t[i], l));
            m.hold = hold ? 1u : 0u;
            m.heldPeak = 0.0f;
            if (hold) m.overs.begin();
            else m.overs.clear();
        }
    }
}

}  // namespace

uint32_t beginReadings(SnapHeader *live, SnapHeader *next) N60_RT_NONBLOCKING {
    holdReadings(live, true);
    holdReadings(next, true);
    int64_t most = 0;
    uint32_t was[N60_GRAPH_MAX_CHANNELS], now[N60_GRAPH_MAX_CHANNELS];
    const StageRec *t = stages(next);
    for (uint32_t i = 0; i < next->stageCount; ++i) {
        if (!keepsReadings(t[i])) continue;
        const StageRec *a = sameStage(live, t[i]);
        if (a == nullptr) continue;
        snapshotLaneLatency(live, static_cast<uint32_t>(a - stages(live)) + 1, was);
        snapshotLaneLatency(next, i + 1, now);
        if (!isMeter(t[i])) {
            most = std::max(most, beginProtectionReadings(live, *a, was, next, t[i], now));
            continue;
        }
        for (uint32_t l = 0; l < t[i].laneCount; ++l) {
            const uint32_t lane = t[i].laneFirst + l;
            const MeterLane *m = meterAt(live, a, lane);
            if (m == nullptr) continue;
            const int64_t ahead = static_cast<int64_t>(was[lane]) - static_cast<int64_t>(now[lane]);
            reinterpret_cast<MeterLane *>(laneState(next, t[i], l))->overs.begin(m->overs, ahead);
            most = std::max(most, ahead < 0 ? -ahead : ahead);
        }
    }
    return static_cast<uint32_t>(most);
}

void releaseReadings(SnapHeader *h) N60_RT_NONBLOCKING { holdReadings(h, false); }

void commitReadings(SnapHeader *live, SnapHeader *next, bool nextHeard, uint64_t played, uint32_t frames) N60_RT_NONBLOCKING {
    const StageRec *a = stages(live);
    for (uint32_t i = 0; i < live->stageCount; ++i) {
        if (!keepsReadings(a[i])) continue;
        const StageRec *b = sameStage(next, a[i]);
        if (!isMeter(a[i])) {
            commitProtectionReadings(live, a[i], next, b, nextHeard, played, frames);
            continue;
        }
        for (uint32_t l = 0; l < a[i].laneCount; ++l) {
            commitMeter(*reinterpret_cast<MeterLane *>(laneState(live, a[i], l)), meterAt(next, b, a[i].laneFirst + l), nextHeard, played, frames);
        }
    }
    // What only the new graph has.
    const StageRec *t = stages(next);
    for (uint32_t i = 0; i < next->stageCount; ++i) {
        if (!keepsReadings(t[i])) continue;
        const StageRec *was = sameStage(live, t[i]);
        if (!isMeter(t[i])) {
            if (was == nullptr) commitProtectionReadings(next, t[i], live, nullptr, false, 0, 0);
            else commitNewProtectionLanes(next, t[i], *was);
            continue;
        }
        for (uint32_t l = 0; l < t[i].laneCount; ++l) {
            if (meterAt(live, was, t[i].laneFirst + l) != nullptr) continue;
            commitMeter(*reinterpret_cast<MeterLane *>(laneState(next, t[i], l)), nullptr, false, 0, 0);
        }
    }
}

void settleReadings(SnapHeader *h) N60_RT_NONBLOCKING {
    const StageRec *t = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (t[i].kind == N60_STAGE_PROTECTION) commitProtectionReadings(h, t[i], h, nullptr, false, 0, 0);
        if (!isMeter(t[i])) continue;
        for (uint32_t l = 0; l < t[i].laneCount; ++l) commitMeter(*reinterpret_cast<MeterLane *>(laneState(h, t[i], l)), nullptr, false, 0, 0);
    }
}

void hearReadings(SnapHeader *live, SnapHeader *next) N60_RT_NONBLOCKING {
    const StageRec *t = stages(next);
    for (uint32_t i = 0; i < next->stageCount; ++i) {
        if (!keepsReadings(t[i])) continue;
        const StageRec *was = sameStage(live, t[i]);
        if (was == nullptr) continue;
        if (!isMeter(t[i])) {
            hearProtectionReadings(live, *was, next, t[i]);
            continue;
        }
        for (uint32_t l = 0; l < t[i].laneCount; ++l) {
            MeterLane *a = meterAt(live, was, t[i].laneFirst + l);
            if (a != nullptr) reinterpret_cast<MeterLane *>(laneState(next, t[i], l))->overs.hear(a->overs);
        }
    }
}

uint64_t foldReadings(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING {
    if (from == nullptr || to == nullptr) return 0;
    uint64_t moved = 0;
    const StageRec *dst = stages(to);
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        if (!keepsReadings(dst[i])) continue;
        const StageRec *src = sameStage(from, dst[i]);
        if (src == nullptr) continue;
        if (!isMeter(dst[i])) {
            moved += foldProtectionReadings(from, *src, to, dst[i]);
            continue;
        }
        for (uint32_t l = 0; l < dst[i].laneCount; ++l) {
            MeterLane *a = meterAt(from, src, dst[i].laneFirst + l);
            if (a == nullptr) continue;
            MeterLane &b = *reinterpret_cast<MeterLane *>(laneState(to, dst[i], l));
            atomicMaxFloat(b.peakBits, bitsToFloat(a->peakBits.exchange(0, std::memory_order_relaxed)));
            const uint64_t over = a->overRange.exchange(0, std::memory_order_relaxed);
            if (over != 0) b.overRange.fetch_add(over, std::memory_order_relaxed);
            b.overs.follow(a->overs);
            moved += sizeof(uint32_t) + 2 * sizeof(uint64_t);
        }
    }
    return moved;
}

bool readDynamics(SnapHeader *live, SnapHeader *snap, uint32_t stageId, uint32_t lane, n60_dynamics_readback *out) {
    const StageRec *r = findStage(snap, stageId);
    if (r == nullptr) return false;
    if (r->kind == N60_STAGE_PROTECTION) {
        n60_dynamics_readback before{};  // all 0 when the graph being heard is this one or lacks the stage or lane
        const StageRec *heard = live != nullptr && live != snap ? findStage(live, stageId) : nullptr;
        if (heard != nullptr && !coversProtectionLane(*r, lane)) return false;
        if (heard != nullptr) (void)readProtectionDynamics(live, *heard, lane, &before);
        if (!readProtectionDynamics(snap, *r, lane, out)) return false;
        out->grMaxDb = std::max(out->grMaxDb, before.grMaxDb);
        out->inTruePeak = std::max(out->inTruePeak, before.inTruePeak);
        out->outTruePeak = std::max(out->outTruePeak, before.outTruePeak);
        out->reserved += before.reserved;
        out->riderMaxDb = std::max(out->riderMaxDb, before.riderMaxDb);
        out->inTruePeakPreRider = std::max(out->inTruePeakPreRider, before.inTruePeakPreRider);
        return true;
    }
    if (r->kind == N60_STAGE_THERMAL_LIMIT) return readThermalDynamics(snap, *r, lane, out);
    if (r->kind == N60_STAGE_DEESS) return readDeEss(snap, *r, lane, out);
    return readDspDynamics(snap, *r, lane, out);
}

bool readMeter(SnapHeader *live, SnapHeader *snap, uint32_t stageId, uint32_t lane, float *peak, float *rms) {
    const StageRec *r = nullptr;
    MeterLane *m = meterLane(snap, stageId, lane, r);
    if (m == nullptr) return false;
    MeterLane *heard = heardMeterLane(live, snap, *r, lane);
    const float before = heard != nullptr ? bitsToFloat(heard->peakBits.exchange(0, std::memory_order_acquire)) : 0.0f;
    *peak = std::max(before, bitsToFloat(m->peakBits.exchange(0, std::memory_order_relaxed)));
    *rms = bitsToFloat(m->rmsBits.load(std::memory_order_relaxed));
    return true;
}

namespace {

void runSanitise(float *buf, uint32_t frames, uint64_t &bad) {
    for (uint32_t i = 0; i < frames; ++i) {
        if (!(std::fabs(buf[i]) <= FLT_MAX)) {  // false for NaN and Inf
            buf[i] = 0.0f;
            ++bad;
        }
    }
}

void runMeter(MeterLane &m, const float *buf, uint32_t frames) {
    // E20 S3: peak, over-range count and the double-precision energy sum run four samples at a time. Peak and count are
    // exact whatever the order; the energy sum has a fixed grouping (two f64x2 accumulators, then the tail), the same in
    // the SIMD and scalar builds.
    using namespace simd;
    f32x4 pk = splat4(0.0f), cnt = splat4(0.0f);
    const f32x4 one = splat4(1.0f), zero = splat4(0.0f);
    f64x2 s0 = splat2(0.0), s1 = splat2(0.0);
    uint32_t i = 0;
    for (; i + 4 <= frames; i += 4) {
        const f32x4 v = load4(buf + i);
        const f32x4 a = abs(v);
        pk = maxGt(a, pk);
        cnt = add(cnt, selectGt(a, one, one, zero));  // false for NaN
        const f64x2 d0 = toDouble(lane(v, 0), lane(v, 1)), d1 = toDouble(lane(v, 2), lane(v, 3));
        s0 = fma(d0, d0, s0);
        s1 = fma(d1, d1, s1);
    }
    float peak = hmax(pk);
    uint64_t over = static_cast<uint64_t>(hsum(cnt));
    double sum = hsum(add(s0, s1));
    for (; i < frames; ++i) {
        const float a = std::fabs(buf[i]);
        peak = a > peak ? a : peak;
        over += a > 1.0f ? 1u : 0u;
        sum = std::fma(double(buf[i]), double(buf[i]), sum);
    }
    m.overs.all += over;
    if (m.hold != 0) {
        m.heldPeak = std::max(m.heldPeak, peak);
    } else {
        if (over != 0) m.overRange.fetch_add(over, std::memory_order_relaxed);
        atomicMaxFloat(m.peakBits, peak);
    }
    m.rmsBits.store(floatBits(static_cast<float>(std::sqrt(sum / frames))), std::memory_order_relaxed);
}

// ABI v44 (E33 S10): the input-over detector of a METER_IN lane. Params: [0] detect, [1] generation. Detect 0 does nothing.
void runInputOvers(SnapHeader *h, const StageRec &r, MeterLane &m, const float *buf, uint32_t frames) {
    const float *p = paramsOf(h, r);
    const uint32_t gen = static_cast<uint32_t>(p[1]);
    if (gen != m.oversGen) {
        m.oversGen = gen;
        m.inputOvers.store(0, std::memory_order_relaxed);
    }
    if (p[0] < 0.5f) {
        m.oversWasOn = 0;
        return;
    }
    if (m.oversWasOn == 0) {
        m.over.clear();
        m.oversWasOn = 1;
    }
    const uint64_t n = oversCount(m.over, buf, frames, oversFactorForRate(h->sampleRate));
    if (n != 0) m.inputOvers.fetch_add(n, std::memory_order_relaxed);
}

void runGain(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float target = paramsOf(h, r)[0];
    const bool retarget = target != r.applied;
    r.applied = target;
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        GainLane &g = *reinterpret_cast<GainLane *>(laneState(h, r, l));
        if (retarget) {
            g.remaining = h->rampFrames;
            g.target = target;
            g.step = (target - g.cur) / static_cast<float>(h->rampFrames);
        }
        float *buf = lanes[r.laneFirst + l];
        uint32_t i = 0;
        const uint32_t n = std::min(g.remaining, frames);
        // Computed from the destination so the last ramp sample is exactly the target
        // and the ramp is monotone in float.
        for (; i < n; ++i) {
            --g.remaining;
            g.cur = g.target - g.step * static_cast<float>(g.remaining);
            buf[i] *= g.cur;
        }
        simd::scale(buf + i, frames - i, g.cur);
    }
}

void runMSEncode(float *a, float *b, uint32_t frames) {
    const simd::f32x4 half = simd::splat4(0.5f);
    uint32_t i = 0;
    for (; i + 4 <= frames; i += 4) {
        const simd::f32x4 l = simd::load4(a + i), r = simd::load4(b + i);
        simd::store4(a + i, simd::mul(half, simd::add(l, r)));
        simd::store4(b + i, simd::mul(half, simd::sub(l, r)));
    }
    for (; i < frames; ++i) {
        const float l = a[i], r = b[i];
        a[i] = 0.5f * (l + r);
        b[i] = 0.5f * (l - r);
    }
}

void runMSDecode(float *a, float *b, uint32_t frames) {
    uint32_t i = 0;
    for (; i + 4 <= frames; i += 4) {
        const simd::f32x4 m = simd::load4(a + i), s = simd::load4(b + i);
        simd::store4(a + i, simd::add(m, s));
        simd::store4(b + i, simd::sub(m, s));
    }
    for (; i < frames; ++i) {
        const float m = a[i], s = b[i];
        a[i] = m + s;
        b[i] = m - s;
    }
}

// E20 R3 critical path: PEQ lane pairs are independent, so a stage with enough work runs them as jobs (mode kPeqMode).
// peqPrepare starts the coefficient crossfades (control order, calling thread), peqPairRun renders lanes (2p, 2p+1), and
// peqFinish advances the crossfade counters. runPeq is the three in a row.
void peqPrepare(SnapHeader *h, const StageRec &r) {
    const uint32_t sections = r.paramCount / 4;
    PeqSec *sec = reinterpret_cast<PeqSec *>(bytes(h) + r.coefOff);
    const float *params = paramsOf(h, r);
    const uint32_t ramp = h->rampFrames;
    // A changed section is rendered twice: old coefficients, and new coefficients with state
    // continued from the old section. The two outputs are crossfaded over the ramp window and the
    // old one is dropped. An edit that lands during a crossfade starts the next one afterwards.
    // A prepared pair differs (E33 G125): see peqWarmFrames (snapshot.hpp) and peqPairRun.
    for (uint32_t s = 0; s < sections; ++s) {
        const float *p = params + 4 * s;
        PeqSec &q = sec[s];
        // E33 G124: the two halves of a prepared biquad are one design. They start their crossfades in the same call or
        // not at all, so new poles never run with old zeros. An unstable denominator keeps both as they are.
        if (p[0] == 9.0f && s + 1 < sections && p[4] == 10.0f) {
            PeqSec &d = sec[s + 1];
            const uint32_t pairForm = p[7] != 0.0f ? 1u : 0u;  // a flip redesigns the numerator
            bool changed = pairForm != q.form;
            for (int j = 0; j < 4; ++j) changed = changed || p[j] != q.seen[j] || p[4 + j] != d.seen[j];
            if (changed && q.xfLeft == 0 && d.xfLeft == 0 && designPeqSection(p + 4, nullptr, h->sampleRate, d.nxt)
                && designPeqSection(p, p + 4, h->sampleRate, q.nxt)) {
                for (int j = 0; j < 4; ++j) {
                    q.seen[j] = p[j];
                    d.seen[j] = p[4 + j];
                }
                q.form = pairForm;
                q.xfLeft = d.xfLeft = ramp;
                q.warmLeft = d.warmLeft = peqWarmFrames(d.nxt, h->sampleRate);
                for (uint32_t l = 0; l < r.laneCount; ++l) {
                    PeqLane &st = *reinterpret_cast<PeqLane *>(laneState(h, r, l));
                    for (uint32_t k = s; k < s + 2; ++k) st.zn[k][0] = st.zn[k][1] = 0.0;
                }
            }
            ++s;
            continue;
        }
        const uint32_t form = (p[0] == 9.0f && s + 1 < sections && p[7] != 0.0f) ? 1u : 0u;
        if (q.xfLeft != 0 || (form == q.form && p[0] == q.seen[0] && p[1] == q.seen[1] && p[2] == q.seen[2] && p[3] == q.seen[3])) continue;
        if (!designPeqSection(p, s + 1 < sections ? p + 4 : nullptr, h->sampleRate, q.nxt)) {
            for (int j = 0; j < 4; ++j) q.seen[j] = p[j];  // unreachable for validated values; keep the old design
            q.form = form;
            continue;
        }
        for (int j = 0; j < 4; ++j) q.seen[j] = p[j];
        q.form = form;
        q.xfLeft = ramp;
        for (uint32_t l = 0; l < r.laneCount; ++l) {
            PeqLane &st = *reinterpret_cast<PeqLane *>(laneState(h, r, l));
            st.zn[s][0] = st.z[s][0];
            st.zn[s][1] = st.z[s][1];
        }
    }
}

// E20 S3: lanes run two at a time in one f64x2 per state variable (lanes are independent, so each lane's arithmetic is
// exactly what a single-lane run does). An odd last lane pairs with a copy of itself and only its own state is stored.
// Every multiply-add is a fused fma in both the SIMD and scalar builds, so the two builds agree bit for bit.
void peqPairRun(SnapHeader *h, const StageRec &r, float *const *lanes, uint32_t frames, uint32_t l) N60_RT_NONBLOCKING {
    const uint32_t sections = r.paramCount / 4;
    PeqSec *sec = reinterpret_cast<PeqSec *>(bytes(h) + r.coefOff);
    const uint32_t ramp = h->rampFrames;
    using simd::f64x2;
    {
        const bool two = l + 1 < r.laneCount;
        PeqLane &sa = *reinterpret_cast<PeqLane *>(laneState(h, r, l));
        PeqLane &sb = two ? *reinterpret_cast<PeqLane *>(laneState(h, r, l + 1)) : sa;
        float *bufA = lanes[r.laneFirst + l];
        float *bufB = two ? lanes[r.laneFirst + l + 1] : bufA;
        f64x2 z0[N60_PEQ_MAX_SECTIONS], z1[N60_PEQ_MAX_SECTIONS], n0[N60_PEQ_MAX_SECTIONS], n1[N60_PEQ_MAX_SECTIONS];
        uint32_t xf[N60_PEQ_MAX_SECTIONS], warm[N60_PEQ_MAX_SECTIONS];
        const double *live[N60_PEQ_MAX_SECTIONS];
        for (uint32_t s = 0; s < sections; ++s) {
            z0[s] = simd::pair(sa.z[s][0], sb.z[s][0]);
            z1[s] = simd::pair(sa.z[s][1], sb.z[s][1]);
            n0[s] = simd::pair(sa.zn[s][0], sb.zn[s][0]);
            n1[s] = simd::pair(sa.zn[s][1], sb.zn[s][1]);
            xf[s] = sec[s].xfLeft;
            warm[s] = sec[s].warmLeft;
            live[s] = sec[s].cur;
        }
        const auto tick = [](const double *c, f64x2 &s0, f64x2 &s1, f64x2 in) {  // transposed direct form II
            const f64x2 out = simd::fma(simd::splat2(c[0]), in, s0);
            s0 = simd::fma(simd::splat2(-c[3]), out, simd::fma(simd::splat2(c[1]), in, s1));
            s1 = simd::fma(simd::splat2(-c[4]), out, simd::mul(simd::splat2(c[2]), in));
            return out;
        };
        for (uint32_t i = 0; i < frames; ++i) {
            f64x2 x = simd::toDouble(bufA[i], bufB[i]);
            for (uint32_t s = 0; s < sections; ++s) {  // transposed direct form II
                // E33 G125: a changing prepared pair is one filter. Old numerator feeds old denominator and new feeds new,
                // and only the pair's output is mixed: a denominator never hears the other design's numerator.
                if (xf[s] != 0 && (r.preparedMask >> s & 1u) != 0) {
                    const uint32_t d = s + 1;
                    f64x2 y = tick(live[d], z0[d], z1[d], tick(live[s], z0[s], z1[s], x));
                    const f64x2 yn = tick(sec[d].nxt, n0[d], n1[d], tick(sec[s].nxt, n0[s], n1[s], x));
                    if (warm[s] != 0) {
                        --warm[s];
                    } else {
                        const double w = static_cast<double>(ramp - xf[s] + 1) / static_cast<double>(ramp);
                        y = simd::fma(simd::splat2(w), simd::sub(yn, y), y);
                        if (--xf[s] == 0) {
                            for (uint32_t k = s; k <= d; ++k) {
                                z0[k] = n0[k];
                                z1[k] = n1[k];
                                live[k] = sec[k].nxt;
                                xf[k] = 0;
                            }
                        }
                    }
                    x = y;
                    s = d;
                    continue;
                }
                const double *c = live[s];
                const f64x2 b0 = simd::splat2(c[0]), b1 = simd::splat2(c[1]), b2 = simd::splat2(c[2]);
                const f64x2 na1 = simd::splat2(-c[3]), na2 = simd::splat2(-c[4]);
                f64x2 y = simd::fma(b0, x, z0[s]);
                z0[s] = simd::fma(na1, y, simd::fma(b1, x, z1[s]));
                z1[s] = simd::fma(na2, y, simd::mul(b2, x));
                if (xf[s] != 0) {
                    const double *n = sec[s].nxt;
                    const f64x2 yn = simd::fma(simd::splat2(n[0]), x, n0[s]);
                    n0[s] = simd::fma(simd::splat2(-n[3]), yn, simd::fma(simd::splat2(n[1]), x, n1[s]));
                    n1[s] = simd::fma(simd::splat2(-n[4]), yn, simd::mul(simd::splat2(n[2]), x));
                    const double w = static_cast<double>(ramp - xf[s] + 1) / static_cast<double>(ramp);
                    y = simd::fma(simd::splat2(w), simd::sub(yn, y), y);
                    if (--xf[s] == 0) {  // the incoming section takes over, state and all
                        z0[s] = n0[s];
                        z1[s] = n1[s];
                        live[s] = sec[s].nxt;
                    }
                }
                x = y;
            }
            bufA[i] = static_cast<float>(simd::lane(x, 0));
            if (two) bufB[i] = static_cast<float>(simd::lane(x, 1));
        }
        // Quiet tails: the caller runs under the flush-to-zero guard (platform/fpenv.hpp), no manual flush.
        for (uint32_t s = 0; s < sections; ++s) {
            sa.z[s][0] = simd::lane(z0[s], 0);
            sa.z[s][1] = simd::lane(z1[s], 0);
            sa.zn[s][0] = simd::lane(n0[s], 0);
            sa.zn[s][1] = simd::lane(n1[s], 0);
            if (two) {
                sb.z[s][0] = simd::lane(z0[s], 1);
                sb.z[s][1] = simd::lane(z1[s], 1);
                sb.zn[s][0] = simd::lane(n0[s], 1);
                sb.zn[s][1] = simd::lane(n1[s], 1);
            }
        }
    }
}

void peqFinish(SnapHeader *h, const StageRec &r, uint32_t frames) N60_RT_NONBLOCKING {
    const uint32_t sections = r.paramCount / 4;
    PeqSec *sec = reinterpret_cast<PeqSec *>(bytes(h) + r.coefOff);
    for (uint32_t s = 0; s < sections; ++s) {
        PeqSec &q = sec[s];
        if (q.xfLeft == 0) continue;
        const uint32_t warmed = std::min(q.warmLeft, frames);
        q.warmLeft -= warmed;
        if (q.xfLeft <= frames - warmed) {
            std::memcpy(q.cur, q.nxt, sizeof q.cur);
            q.xfLeft = 0;
        } else {
            q.xfLeft -= frames - warmed;
        }
    }
}

// A PEQ stage runs its lane pairs as jobs when there are at least two pairs and the work (section-samples) outweighs the
// two-way hand-off (about 2 us): 8192 section-samples at roughly 0.3 ns each. Static per stage and block size.
constexpr uint32_t kPeqParallelMinWork = 8192;
bool peqParallelWorthIt(const StageRec &r, uint32_t frames) N60_RT_NONBLOCKING {
    if (r.kind != N60_STAGE_PEQ || r.laneCount < 4 || r.laneCount > N60_GRAPH_MAX_CHANNELS) return false;
    return uint64_t(r.paramCount / 4) * r.laneCount * frames >= kPeqParallelMinWork;
}

void runPeq(SnapHeader *h, const StageRec &r, float *const *lanes, uint32_t frames) {
    peqPrepare(h, r);
    for (uint32_t l = 0; l < r.laneCount; l += 2) peqPairRun(h, r, lanes, frames, l);
    peqFinish(h, r, frames);
}

void runDelay(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const uint32_t target = static_cast<uint32_t>(paramsOf(h, r)[0]);
    const uint32_t ramp = h->rampFrames;
    const uint32_t ringSize = r.capacity + 1;
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        DelayLane &d = *reinterpret_cast<DelayLane *>(laneState(h, r, l));
        float *ring = reinterpret_cast<float *>(&d + 1);
        if (d.xfLeft == 0) {
            if (target != d.dCur) {
                d.dNew = target;
                d.xfLeft = ramp;
            }
        } else if (target == d.dNew) {
            d.pending = -1;
        } else {
            d.pending = static_cast<int32_t>(target);
        }
        float *buf = lanes[r.laneFirst + l];
        uint32_t wp = d.wp;
        for (uint32_t i = 0; i < frames; ++i) {
            ring[wp] = buf[i];
            int64_t oi = int64_t(wp) - d.dCur;
            if (oi < 0) oi += ringSize;
            float y = ring[oi];
            if (d.xfLeft != 0) {
                int64_t ni = int64_t(wp) - d.dNew;
                if (ni < 0) ni += ringSize;
                const float t = static_cast<float>(ramp - d.xfLeft + 1) / static_cast<float>(ramp);
                y += t * (ring[ni] - y);
                if (--d.xfLeft == 0) {
                    d.dCur = d.dNew;
                    if (d.pending >= 0 && static_cast<uint32_t>(d.pending) != d.dCur) {
                        d.dNew = static_cast<uint32_t>(d.pending);
                        d.xfLeft = ramp;
                    }
                    d.pending = -1;
                }
            }
            buf[i] = y;
            if (++wp == ringSize) wp = 0;
        }
        d.wp = wp;
    }
    r.applied = static_cast<float>(target);
}

}  // namespace

namespace {

enum class UpstreamKind { Stateless, Carry, Fir, Refuse };

// How a stage ahead of a lazily carried FIR is treated (E9 S2d, G9). Carry: plain-data state in the lanes, the
// coefficient block (PEQ) and the shared block, copied whole. Stateless: no audible state (the meters and taps are
// read-only observers). Fir: an upstream convolver, exact only if it was itself copied whole. Refuse: any other
// stateful kind (the denoiser's spectral state is too large to copy within a callback budget, the rest are not yet
// proven copyable); the FIR behind it is not carried in lockstep and warms in full.
UpstreamKind upstreamKindOf(uint32_t kind) {
    switch (kind) {
        case N60_STAGE_SANITISE:
        case N60_STAGE_METER_IN:
        case N60_STAGE_METER_OUT:
        case N60_STAGE_MS_ENCODE:
        case N60_STAGE_MS_DECODE:
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN: return UpstreamKind::Stateless;
        case N60_STAGE_GAIN:
        case N60_STAGE_PEQ:
        case N60_STAGE_COMPRESSOR:
        case N60_STAGE_EXPANDER:
        case N60_STAGE_DYN_EQ:
        case N60_STAGE_BASS_MGMT:
        case N60_STAGE_STEREO_CROSSOVER:
        case N60_STAGE_AMBIENT:
        case N60_STAGE_CLEANUP: return UpstreamKind::Carry;
        case N60_STAGE_FIR: return UpstreamKind::Fir;
        // Named as refused (E9 S5, G10): each keeps running state that is not proven copyable in lockstep (all-pass and
        // crossover histories, the gate and routing ramps, the generator and external processor, the image, loudness,
        // de-ess and multiband detectors), so a lazily carried FIR behind one warms in full. test_conv_rebuild covers
        // every kind below at the eight standard rates. Any new stateful kind must be added here deliberately.
        case N60_STAGE_CROSSFEED:
        case N60_STAGE_CROSSTALK:
        case N60_STAGE_UPMIX:  // E14 S2: STFT, decorrelator and pass-through state; warms for a frame plus the warm-up
        case N60_STAGE_HEADPHONE:
        case N60_STAGE_PAUSE_GATE:
        case N60_STAGE_FRAC_DELAY:
        case N60_STAGE_ROUTE:
        case N60_STAGE_XOVER:
        case N60_STAGE_GENERATOR:
        case N60_STAGE_EXTERNAL:
        case N60_STAGE_IMAGE:
        case N60_STAGE_LOUDNESS:
        case N60_STAGE_DEESS:
        case N60_STAGE_MULTIBAND:
        case N60_STAGE_DYN_RESTORE_HPR:  // E38 S18: separator arena, rings and the ceiling queue
        case N60_STAGE_MIMO:
        case N60_STAGE_MIMO_ROUTED:
        default: return UpstreamKind::Refuse;
    }
}

// Bytes a carried stage copies: lanes, PEQ coefficients, and the shared block (its extent is the gap to the next
// stage's parameters, which is the aligned shared size the arena was planned with). 0 when the stages differ.
bool upstreamBytes(const SnapHeader *from, const SnapHeader *to, uint32_t j, size_t &lanes, size_t &coef, size_t &shared) {
    const StageRec &x = stages(const_cast<SnapHeader *>(from))[j];
    const StageRec &y = stages(const_cast<SnapHeader *>(to))[j];
    // The shared block holds coefficients designed for one rate, so a rate change refuses the carry.
    if (from->sampleRate != to->sampleRate || x.kind != y.kind || x.id != y.id || x.laneCount != y.laneCount || x.stateStride != y.stateStride ||
        x.paramCount != y.paramCount) {
        return false;
    }
    lanes = static_cast<size_t>(y.stateStride) * y.laneCount;
    coef = y.kind == N60_STAGE_PEQ ? sizeof(PeqSec) * (y.paramCount / kPeqParamsPerSection) : 0;
    shared = 0;
    // Fail closed: the shared extent is bounded by the next stage, which always exists for an upstream stage.
    if (j + 1 >= to->stageCount || j + 1 >= from->stageCount) return false;
    {
        const StageRec &ny = stages(const_cast<SnapHeader *>(to))[j + 1];
        const StageRec &nx = stages(const_cast<SnapHeader *>(from))[j + 1];
        if (ny.paramsOff < y.sharedOff || nx.paramsOff < x.sharedOff) return false;
        shared = ny.paramsOff - y.sharedOff;
        if (shared != nx.paramsOff - x.sharedOff) return false;
    }
    return true;
}

}  // namespace

bool upstreamStateCarriable(const SnapHeader *from, const SnapHeader *to, uint32_t i, uint64_t budget, bool unbudgeted,
                            uint32_t first, const uint8_t *firExact) N60_RT_NONBLOCKING {
    if (i > from->stageCount || i > to->stageCount) return false;
    uint64_t total = 0;
    for (uint32_t j = first; j < i; ++j) {
        const StageRec &y = stages(const_cast<SnapHeader *>(to))[j];
        switch (upstreamKindOf(y.kind)) {
            case UpstreamKind::Stateless: break;
            case UpstreamKind::Refuse: return false;
            case UpstreamKind::Fir:
                if (firExact == nullptr || firExact[j] == 0) return false;
                break;
            case UpstreamKind::Carry: {
                size_t lanes = 0, coef = 0, shared = 0;
                if (!upstreamBytes(from, to, j, lanes, coef, shared)) return false;
                total += lanes + coef + shared;
                break;
            }
        }
    }
    return unbudgeted || total <= budget;
}

uint32_t carryUpstreamState(SnapHeader *from, SnapHeader *to, uint32_t i, uint64_t *budget, uint32_t first) N60_RT_NONBLOCKING {
    if (i > from->stageCount || i > to->stageCount) return 0;
    const StageRec *a = stages(from);
    StageRec *b = stages(to);
    uint32_t copied = 0;
    uint64_t spent = 0;
    for (uint32_t j = first; j < i; ++j) {
        if (upstreamKindOf(b[j].kind) != UpstreamKind::Carry) continue;
        size_t lanes = 0, coef = 0, shared = 0;
        if (!upstreamBytes(from, to, j, lanes, coef, shared)) continue;
        const StageRec &x = a[j];
        StageRec &y = b[j];
        // Callers run upstreamStateCarriable with the same budget first; the parameters are identical (lockstep).
        // The gain-reduction atomics of dynamics lanes and the cleanup detector telemetry atomics are copied too (the pending maximum carries over, wanted); the
        // source is the realtime thread's own and a concurrent control-thread reset can at worst drop one reading.
        std::memcpy(bytes(to) + y.stateOff, bytes(from) + x.stateOff, lanes);
        spent += lanes;
        if (coef != 0) {
            std::memcpy(bytes(to) + y.coefOff, bytes(from) + x.coefOff, coef);
            spent += coef;
        }
        if (shared != 0) {
            std::memcpy(bytes(to) + y.sharedOff, bytes(from) + x.sharedOff, shared);
            spent += shared;
        }
        y.applied = x.applied;
        ++copied;
    }
    if (budget != nullptr) *budget -= std::min(*budget, spent);
    return copied;
}

namespace {

void runStageKind(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames, std::atomic<uint64_t> &sanitisedSamples) {
    switch (r.kind) {
        case N60_STAGE_SANITISE: {
            uint64_t bad = 0;
            for (uint32_t l = 0; l < r.laneCount; ++l) runSanitise(lanes[r.laneFirst + l], frames, bad);
            if (bad != 0) sanitisedSamples.fetch_add(bad, std::memory_order_relaxed);
            break;
        }
        case N60_STAGE_METER_IN:
        case N60_STAGE_METER_OUT:
            for (uint32_t l = 0; l < r.laneCount; ++l) {
                MeterLane &ml = *reinterpret_cast<MeterLane *>(laneState(h, r, l));
                runMeter(ml, lanes[r.laneFirst + l], frames);
                if (r.kind == N60_STAGE_METER_IN && r.paramCount >= 2) runInputOvers(h, r, ml, lanes[r.laneFirst + l], frames);
            }
            break;
        case N60_STAGE_GAIN: runGain(h, r, lanes, frames); break;
        case N60_STAGE_MS_ENCODE: runMSEncode(lanes[r.laneA], lanes[r.laneB], frames); break;
        case N60_STAGE_PEQ: runPeq(h, r, lanes, frames); break;
        case N60_STAGE_MS_DECODE: runMSDecode(lanes[r.laneA], lanes[r.laneB], frames); break;
        case N60_STAGE_DELAY: runDelay(h, r, lanes, frames); break;
        default:
            if (isSystemKind(r.kind)) {
                runSystem(h, r, lanes, frames);
            } else if (isMatrixKind(r.kind)) {
                runMatrix(h, r, lanes, frames);
            } else if (isGeneratorKind(r.kind)) {
                runGenerator(h, r, lanes, frames);
            } else if (isCleanupKind(r.kind)) {
                runCleanup(h, r, lanes, frames);
            } else if (isImageKind(r.kind)) {
                runImage(h, r, lanes, frames);
            } else if (isLoudnessKind(r.kind)) {
                runLoudness(h, r, lanes, frames);
            } else if (isMultibandKind(r.kind)) {
                runMultiband(h, r, lanes, frames);
            } else if (isRestoreKind(r.kind)) {
                runRestore(h, r, lanes, frames);
            } else if (isRouteKind(r.kind)) {
                runRoute(h, r, lanes, frames);
            } else if (isMimoKind(r.kind)) {
                runMimo(h, r, lanes, frames);
            } else {
                runDsp(h, r, lanes, frames);
            }
            break;
    }
}

// E23 S7a: a sheddable stage that is not running plainly goes through its shed state machine (shed.hpp). Sheddable kinds
// never run in a parallel phase or the PEQ and protection job paths, so this is their only way in.
void runStage(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames, std::atomic<uint64_t> &sanitisedSamples) {
    if (shedPlain(h, r)) {
        runStageKind(h, r, lanes, frames, sanitisedSamples);
        return;
    }
    if (shedBefore(h, r, lanes, frames)) runStageKind(h, r, lanes, frames, sanitisedSamples);
    shedAfter(h, r, lanes, frames);
}

}  // namespace

#ifdef N60_GRAPH_PROFILE
// E20 S1: per-stage-kind timing for the benchmark harness. Compiled out of product builds (the symbols below do not
// exist there). Single audio thread only; the harness reads between runs.
namespace {
constexpr uint32_t kProfileKinds = 64;
n60_profile_entry gProfile[kProfileKinds];
}  // namespace
extern "C" void n60_profile_reset(void) { std::memset(gProfile, 0, sizeof gProfile); }
extern "C" uint32_t n60_profile_read(n60_profile_entry *out, uint32_t capacity) {
    uint32_t n = 0;
    for (uint32_t k = 0; k < kProfileKinds && n < capacity; ++k) {
        if (gProfile[k].calls == 0) continue;
        out[n] = gProfile[k];
        out[n].kind = k;
        ++n;
    }
    return n;
}
#endif

namespace {

inline void cpuRelax() {
#if defined(__aarch64__)
    asm volatile("yield" ::: "memory");
#elif defined(__x86_64__) || defined(__i386__)
    asm volatile("pause" ::: "memory");
#else
    std::atomic_signal_fence(std::memory_order_seq_cst);
#endif
}

// After a bounded spin, give the core to a descheduled peer (a worker holding a claimed job, or the caller) so an
// oversubscribed machine (fewer cores than threads, a CI runner) still makes progress. Costs nothing while spins are short.
constexpr uint32_t kSpinsBeforeYield = 4096;
inline void spinWait(uint32_t &spins) N60_RT_NONBLOCKING {
    if (++spins < kSpinsBeforeYield) {
        cpuRelax();
        return;
    }
    spins = 0;
    // yield (sched_yield on POSIX, SwitchToThread on Windows) does not block or allocate. RealtimeSanitizer lists
    // sched_yield as unsafe, so its check is paused for this one call only (an oversubscribed CI runner reaches it).
    N60_RT_TRUST_BEGIN
    N60_RT_SANITIZER_PAUSE();
    std::this_thread::yield();
    N60_RT_SANITIZER_RESUME();
    N60_RT_TRUST_END
}

// Lane `lane` as an index into the stage's lanes, or -1 when the stage does not run on it.
int stageLaneIndex(const StageRec &r, uint32_t lane) N60_RT_NONBLOCKING {
    if (r.laneMask == 0) return (lane >= r.laneFirst && lane - r.laneFirst < r.laneCount) ? static_cast<int>(lane - r.laneFirst) : -1;
    if (((r.laneMask >> lane) & 1u) == 0) return -1;
    return std::popcount(r.laneMask & ((uint64_t(1) << lane) - 1));
}

uint64_t stageLaneBits(const StageRec &r) N60_RT_NONBLOCKING {
    if (r.laneMask != 0) return r.laneMask;
    const uint64_t run = r.laneCount >= 64 ? ~uint64_t(0) : ((uint64_t(1) << r.laneCount) - 1);
    return run << r.laneFirst;
}

// One job: every stage of the phase on one output lane, in stage order.
// E20 R3: the PEQ pair jobs of one stage (job j renders lanes 2j and 2j + 1). Lives on the calling thread's stack.
constexpr uint32_t kPeqMode = 4;
struct PeqPar {
    SnapHeader *h;
    const StageRec *r;
    float *const *lanes;
    uint32_t frames;
};

void runJob(JobHost &j, uint32_t slot, uint32_t job) N60_RT_NONBLOCKING {
    const PhaseDesc &p = j.phase;
    void *scratch = j.scratch[slot];
    if (p.mode == kPeqMode) {
        const PeqPar &x = *static_cast<const PeqPar *>(p.ctx);
        peqPairRun(x.h, *x.r, x.lanes, x.frames, 2 * job);
        return;
    }
    if (p.mode != 0) {  // E20 S10b: a PROTECTION step, job = stage lane
        systemProtectionJob(p.ctx, p.mode, job);
        return;
    }
    uint64_t m = p.laneUnion;
    for (uint32_t k = 0; k < job; ++k) m &= m - 1;
    const uint32_t lane = static_cast<uint32_t>(std::countr_zero(m));
    float *buf = p.lanes[lane];
    const StageRec *table = stages(p.snap);
    for (uint32_t s = 0; s < p.count; ++s) {
        const StageRec &r = table[p.first + s];
        const int k = stageLaneIndex(r, lane);
        if (k < 0) continue;
        if (((p.skip[s] >> k) & 1u) != 0) {
            std::memset(buf, 0, sizeof(float) * p.frames);  // still clearing: silent, input dropped (as the serial path)
            continue;
        }
        if (r.kind == N60_STAGE_FIR) {
            dspFirLaneRun(p.snap, r, static_cast<uint32_t>(k), buf, p.frames, scratch, &j.tails[slot].th);
        } else {
            systemLaneRun(p.snap, r, static_cast<uint32_t>(k), buf, p.frames);
        }
    }
}

bool claimJob(JobHost &j, uint32_t &job) N60_RT_NONBLOCKING {
    uint64_t w = j.claim.load(std::memory_order_acquire);
    for (;;) {
        const uint32_t idx = static_cast<uint32_t>(w >> 16) & 0xFFFFu, count = static_cast<uint32_t>(w) & 0xFFFFu;
        if (idx >= count) return false;
        if (j.claim.compare_exchange_weak(w, w + 0x10000u, std::memory_order_acq_rel, std::memory_order_acquire)) {
            job = idx;
            return true;
        }
    }
}

// Wakes the host's workers once per callback (they spin on claims until jobHostEnd).
void wakeWorkers(JobHost &j) N60_RT_NONBLOCKING {
    if (j.woken) return;
    j.woken = true;
    j.active.store(1, std::memory_order_release);
    const n60_graph_wake_fn wake = j.wake.load(std::memory_order_acquire);
    const uint32_t w = j.workers.load(std::memory_order_relaxed);
    if (wake != nullptr && w != 0) {
        N60_RT_TRUST_BEGIN  // the host's wake function is documented to only signal a semaphore (graph.h)
        wake(j.wakeContext, w);
        N60_RT_TRUST_END
        j.wakes.fetch_add(1, std::memory_order_relaxed);
    }
}

// E20 S6b (G21), G29: the FIR tail job. The posting thread (the caller, or a worker running a lane job) publishes it in its
// own slot; join runs it on the posting thread when no other thread has claimed it, else waits for the claimer. Idle
// workers (and the caller while it waits for a phase) scan every slot. The caller wakes the workers on its first post.
void tailPost(void *ctx, void (*fn)(void *, void *), void *arg) N60_RT_NONBLOCKING {
    TailSlot &t = *static_cast<TailSlot *>(ctx);
    if (t.index == 0) wakeWorkers(*t.host);
    t.job.fn = fn;
    t.job.arg = arg;
    t.job.state.store(1, std::memory_order_release);
}
void tailJoin(void *ctx) N60_RT_NONBLOCKING {
    TailSlot &t = *static_cast<TailSlot *>(ctx);
    JobHost &j = *t.host;
    uint32_t expect = 1;
    if (t.job.state.compare_exchange_strong(expect, 2, std::memory_order_acq_rel, std::memory_order_acquire)) {
        N60_RT_TRUST_BEGIN  // the job is conv tail work: FFT and multiply-adds, no allocation or lock
        t.job.fn(t.job.arg, j.scratch[t.index]);
        N60_RT_TRUST_END
        j.jobsOnCaller.fetch_add(1, std::memory_order_relaxed);
    } else {  // another thread claimed it
        j.lateJoins.fetch_add(1, std::memory_order_relaxed);
        uint32_t spins = 0;
        while (t.job.state.load(std::memory_order_acquire) != 3) spinWait(spins);
        j.jobsOnWorkers.fetch_add(1, std::memory_order_relaxed);
    }
    t.job.state.store(0, std::memory_order_relaxed);
}
// Any thread that is idle: claims a posted tail job of another slot (never its own, which its owner joins itself).
bool tailHelp(JobHost &j, uint32_t self) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i <= N60_GRAPH_MAX_WORKERS; ++i) {
        if (i == self) continue;
        TailJob &t = j.tails[i].job;
        if (t.state.load(std::memory_order_relaxed) != 1) continue;
        uint32_t expect = 1;
        if (!t.state.compare_exchange_strong(expect, 2, std::memory_order_acq_rel, std::memory_order_acquire)) continue;
        N60_RT_TRUST_BEGIN
        t.fn(t.arg, j.scratch[self]);
        N60_RT_TRUST_END
        t.state.store(3, std::memory_order_release);
        return true;
    }
    return false;
}

// Publishes the phase already written to j.phase as `jobs` jobs, runs jobs on this thread and joins.
void publishAndJoin(JobHost &j, uint32_t jobs) N60_RT_NONBLOCKING {
    wakeWorkers(j);
    j.done.store(0, std::memory_order_relaxed);
    ++j.generation;
    j.claim.store((uint64_t(j.generation) << 32) | jobs, std::memory_order_release);
    uint32_t job = 0, mine = 0;
    while (claimJob(j, job)) {
        runJob(j, 0, job);
        j.done.fetch_add(1, std::memory_order_release);
        ++mine;
    }
    if (j.done.load(std::memory_order_acquire) != jobs) {  // a worker claimed a job and has not finished it
        j.lateJoins.fetch_add(1, std::memory_order_relaxed);
        uint32_t spins = 0;
        while (j.done.load(std::memory_order_acquire) != jobs) {
            if (tailHelp(j, 0)) spins = 0; else spinWait(spins);
        }
    }
    j.parallelPhases.fetch_add(1, std::memory_order_relaxed);
    j.jobsOnCaller.fetch_add(mine, std::memory_order_relaxed);
    j.jobsOnWorkers.fetch_add(jobs - mine, std::memory_order_relaxed);
}

// Runs the phase [first, first + count) as jobs. False (nothing done) when it has fewer than two lanes.
bool runPhaseParallel(JobHost &j, SnapHeader *h, float *const *lanes, uint32_t frames, uint32_t first, uint32_t count) N60_RT_NONBLOCKING {
    StageRec *table = stages(h);
    uint64_t unionMask = 0;
    for (uint32_t s = 0; s < count; ++s) unionMask |= stageLaneBits(table[first + s]);
    const uint32_t jobs = static_cast<uint32_t>(std::popcount(unionMask));
    if (jobs < 2) return false;
    PhaseDesc &p = j.phase;
    p.snap = h;
    p.lanes = lanes;
    p.frames = frames;
    p.first = first;
    p.count = count;
    p.laneUnion = unionMask;
    p.mode = 0;
    p.ctx = nullptr;
    // History resets spend the callback's byte budget, which only this thread may touch, in the serial order.
    for (uint32_t s = 0; s < count; ++s) {
        uint64_t skip = 0;
        const StageRec &r = table[first + s];
        if (r.kind == N60_STAGE_FIR) {
            for (uint32_t k = 0; k < r.laneCount; ++k) {
                if (!dspFirLaneReady(h, r, k)) skip |= uint64_t(1) << k;
            }
        } else {
            systemLanePrepare(h, table[first + s]);
        }
        p.skip[s] = skip;
    }
    publishAndJoin(j, jobs);
    for (uint32_t s = 0; s < count; ++s) {
        if (table[first + s].kind != N60_STAGE_FIR) systemLaneFinish(h, table[first + s], frames);
    }
    return true;
}

}  // namespace

void jobHostRunPhase(JobHost &j, uint32_t mode, void *ctx, uint32_t jobs) N60_RT_NONBLOCKING {
    j.phase.mode = mode;
    j.phase.ctx = ctx;
    publishAndJoin(j, jobs);
}

void jobHostEnd(JobHost &j) N60_RT_NONBLOCKING {
    if (!j.woken) return;
    j.woken = false;
    j.active.store(0, std::memory_order_release);
}

uint32_t jobHostWorkerRun(JobHost &j, uint32_t workerIndex) N60_RT_NONBLOCKING {
    if (workerIndex == 0 || workerIndex > N60_GRAPH_MAX_WORKERS || j.scratch[workerIndex] == nullptr) return 0;
    // Same floating-point environment as the calling thread, so a lane's bits do not depend on who ran it.
    const ScopedFlushToZero flushGuard;
    uint32_t ran = 0, job = 0, spins = 0;
    while (j.active.load(std::memory_order_acquire) != 0 && workerIndex <= j.workers.load(std::memory_order_relaxed)) {
        if (claimJob(j, job)) {
            runJob(j, workerIndex, job);
            j.done.fetch_add(1, std::memory_order_release);
            ++ran;
            spins = 0;
        } else if (tailHelp(j, workerIndex)) {
            ++ran;
            spins = 0;
        } else {
            spinWait(spins);
        }
    }
    return ran;
}

void runSnapshot(SnapHeader *h, float *const *lanes, uint32_t frames, std::atomic<uint64_t> &sanitisedSamples,
                 bool follower, JobHost *jobs) N60_RT_NONBLOCKING {
    h->follower = follower ? 1u : 0u;
    StageRec *table = stages(h);
    const bool parallel = jobs != nullptr && jobs->workers.load(std::memory_order_relaxed) != 0;
    if (parallel) {
        if (!jobs->tailsReady) {  // once, before any worker has been woken
            for (TailSlot &t : jobs->tails) t.th = conv::TailHost{&t, &tailPost, &tailJoin};
            jobs->tailsReady = true;
        }
        h->tailHost = &jobs->tails[0].th;
    } else {
        h->tailHost = nullptr;
    }
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        StageRec &r = table[i];
#ifdef N60_GRAPH_PROFILE
        const auto t0 = n60::rtNow();
#endif
        if (parallel && r.phase != 0) {
            uint32_t end = i + 1;
            while (end < h->stageCount && table[end].phase == r.phase) ++end;
            if (runPhaseParallel(*jobs, h, lanes, frames, i, end - i)) {
#ifdef N60_GRAPH_PROFILE
                // The whole phase is timed here, on the calling thread, and attributed to its first stage's kind: workers
                // never write the profile counters (E20 S5, G7).
                const auto t1 = n60::rtNow();
                if (r.kind < kProfileKinds) {
                    n60_profile_entry &e = gProfile[r.kind];
                    e.ns += static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(t1 - t0).count());
                    e.calls += 1;
                    e.frames += frames;
                    for (uint32_t k = i; k < end; ++k) e.laneFrames += static_cast<uint64_t>(frames) * (table[k].laneCount != 0 ? table[k].laneCount : 1u);
                }
#endif
                // E20 S6 (G22): after this snapshot's last parallel phase the workers have nothing left to claim, so they
                // are released (they return to their semaphore) instead of spinning to the end of the callback. A second
                // snapshot in the same callback (a rebuild fade) wakes them again for its own phases.
                if (end >= h->parallelEnd) jobHostEnd(*jobs);  // G27: precomputed at build, no scan
                i = end - 1;
                continue;
            }
        }
        if (parallel && peqParallelWorthIt(r, frames)) {
            peqPrepare(h, r);
            PeqPar x{h, &r, lanes, frames};
            jobHostRunPhase(*jobs, kPeqMode, &x, (r.laneCount + 1) / 2);
            peqFinish(h, r, frames);
#ifdef N60_GRAPH_PROFILE
            const auto t1 = n60::rtNow();
            if (r.kind < kProfileKinds) {
                n60_profile_entry &e = gProfile[r.kind];
                e.ns += static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(t1 - t0).count());
                e.calls += 1;
                e.frames += frames;
                e.laneFrames += static_cast<uint64_t>(frames) * r.laneCount;
            }
#endif
            if (i + 1 >= h->parallelEnd) jobHostEnd(*jobs);
            continue;
        }
        if (parallel && r.kind == N60_STAGE_PROTECTION && r.laneCount >= 2 && jobs->protHi != nullptr) {
            if (systemProtectionParallel(h, r, lanes, frames, *jobs)) {
#ifdef N60_GRAPH_PROFILE
                const auto t1 = n60::rtNow();
                if (r.kind < kProfileKinds) {
                    n60_profile_entry &e = gProfile[r.kind];
                    e.ns += static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(t1 - t0).count());
                    e.calls += 1;
                    e.frames += frames;
                    e.laneFrames += static_cast<uint64_t>(frames) * r.laneCount;
                }
#endif
                if (i + 1 >= h->parallelEnd) jobHostEnd(*jobs);
                continue;
            }
        }
#ifdef N60_GRAPH_PROFILE
        runStage(h, r, lanes, frames, sanitisedSamples);
        const auto t1 = n60::rtNow();
        if (r.kind < kProfileKinds) {
            n60_profile_entry &e = gProfile[r.kind];
            e.ns += static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(t1 - t0).count());
            e.calls += 1;
            e.frames += frames;
            e.laneFrames += static_cast<uint64_t>(frames) * (r.laneCount != 0 ? r.laneCount : 1u);
        }
#else
        runStage(h, r, lanes, frames, sanitisedSamples);
#endif
        // A phase member that ran serially (one lane: its FIR tail may have used the workers) can be the last one.
        if (parallel && (r.phase != 0 || r.kind == N60_STAGE_PROTECTION || r.kind == N60_STAGE_PEQ) && i + 1 >= h->parallelEnd) jobHostEnd(*jobs);
    }
    h->tailHost = nullptr;
}

// E23 S5a. The graph is idle: the lanes hold exact zeros, and only the keep-running stages (meters, input-over detector,
// analyser taps, thermal limiter, upmix, howl guard) see them. Every other stage is skipped.
uint32_t runSnapshotIdle(SnapHeader *h, float *const *lanes, uint32_t frames, std::atomic<uint64_t> &sanitisedSamples,
                     bool settling, JobHost &jobs) N60_RT_NONBLOCKING {
    uint32_t rendered = 0;  // settling stages that needed a full render
    h->follower = 0;
    h->tailHost = nullptr;
    StageRec *table = stages(h);
    const bool parallel = jobs.workers.load(std::memory_order_relaxed) != 0;
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        StageRec &r = table[i];
        if (idleClassOf(r.kind) == IdleClass::Keep) {
            runStage(h, r, lanes, frames, sanitisedSamples);
            continue;
        }
        if (!settling || !idleSettles(r.kind)) continue;
        // E23 S5f: loudness and protection move only their control state, once their filters and rings are silent. Both write
        // nothing then, so the lanes stay exact zeros.
        if (shedPlain(h, r)) {
            if (r.kind == N60_STAGE_LOUDNESS && restLoudness(h, r, lanes, frames)) continue;
            if (r.kind == N60_STAGE_PROTECTION && systemProtectionRest(h, r, lanes, frames)) continue;
        }
        ++rendered;
        // E23 S5e: the same arithmetic as a full render of a silent block, so detectors, gains and measurements reach the
        // state they always did. PROTECTION keeps its two-step job schedule. Other parallel phases run serially here, which is far below a render.
        const bool ran = parallel && r.kind == N60_STAGE_PROTECTION && r.laneCount >= 2 && jobs.protHi != nullptr
            && systemProtectionParallel(h, r, lanes, frames, jobs);
        if (!ran) runStage(h, r, lanes, frames, sanitisedSamples);
        // Exact zeros for the stages after it and for the output: what it wrote is its own decayed residue, below the bound.
        for (uint32_t c = 0; c < h->outputChannels; ++c) std::memset(lanes[c], 0, static_cast<size_t>(frames) * sizeof(float));
    }
    return rendered;
}

}  // namespace n60
