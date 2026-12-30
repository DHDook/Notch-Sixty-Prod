/*
 * Processing-off forward routing (E36 S8b, part of the vd_ring domain, N60_VD_RING_ABI_VERSION 3). App only: the driver
 * repository copies vd_ring.h, not this header.
 *
 * While processing is off and "Silence the Mac when processing is off" is off, the driver input path passes the ring to
 * the DAC unprocessed at the app's volume (S8). S8b makes the forward follow the session's output channel map instead of
 * writing the front pair to DAC channels 0 and 1 (gap G30):
 *   - stereo sessions: the ring's front pair goes to the channels the session routes the full-range left and right buses
 *     to (a pair offset, or several channels); without a map, to channels 0 and 1 (a mono output gets the mean);
 *   - N-channel sessions: each ring channel goes to the physical channel the session maps its programme role to; in a
 *     routed session only roles carried by exactly one non-sub lane (a full-range speaker) are forwarded;
 *   - protection: a bus or role split into ways by an active crossover (Low, Mid, High buses, or a role on several lanes)
 *     never receives the unprocessed full-range signal; with no full-range destination the forward is silent. Subwoofer
 *     outputs never receive the forward. A main speaker the session high-passes for bass management (a full-range bus
 *     above a sub, a non-routed bass-managed role, or a single-lane routed role beside a sub lane) does receive the full
 *     range: the same signal the tap path's pass-through gives it, where macOS plays other apps' audio to the DAC
 *     directly with the switch off. The routed builder reads the map's `routedLaneProgramChannel` and `routedLaneIsSub`
 *     (documented as metering data) as routing data: a lane with no recorded role is never forwarded.
 * The route builders are control-plane (no allocation; they fill a caller array). The routed mix is realtime: no
 * allocation, lock or system call, a fixed-size stack table of at most N60_VD_FORWARD_MAX_ROUTES entries. Latency: zero
 * frames. Rates: any to 384 kHz (the slew is per frame, from n60_vd_forward_step_per_frame). Channels: any ring width, any
 * output buffer layout (interleaved or not). Reset: the gain state is n60_vd_forward (vd_ring.h); routes are plain values.
 */
#ifndef N60_VD_FORWARD_H
#define N60_VD_FORWARD_H

#include <stdint.h>

#include "n60/live_nchannel_render_graph.h"
#include "n60/program_layout.h"
#include "n60/speaker_output_map.h"
#include "n60/vd_ring.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_VD_FORWARD_MAX_ROUTES 64u

/* Ring channel `ringChannel` times `weight` is added to output channel `outChannel` (flattened across the buffer list). */
typedef struct n60_vd_forward_route {
    uint32_t ringChannel;
    uint32_t outChannel;
    float weight;
    uint32_t reserved;
} n60_vd_forward_route;

/* Control plane. Stereo, binaural and any session whose output is a same-device (or aggregate) speaker map. `map` may be
 * NULL (or invalid): the front pair goes to channels 0 and 1 of `outputChannels` (mean of the pair on a mono output).
 * A valid map forwards ring 0 to every LeftFullRange route and ring 1 to every RightFullRange route, and nothing else.
 * Returns the route count written to `routes` (at most `capacity`). */
uint32_t n60_vd_forward_routes_speaker(const N60SameDeviceOutputMap * _Nullable map, uint32_t outputChannels,
                                       n60_vd_forward_route * _Nonnull routes, uint32_t capacity);

/* Control plane. N-channel sessions. `ringLayout` gives the role of each ring channel (the input map's stream layout);
 * `programLayout` and `map` are the graph's. A ring channel whose role is a programme role p is forwarded to
 * `map->physicalChannelForProgram[p]` (non-routed), or, in a routed session, to the physical channel of the one non-sub
 * lane that carries p (roles on several lanes are split into ways and are skipped). Sub outputs never receive the forward.
 * Returns the route count. */
uint32_t n60_vd_forward_routes_nchannel(const N60ProgramChannelLayout * _Nonnull ringLayout,
                                        const N60ProgramChannelLayout * _Nonnull programLayout,
                                        const N60LiveNChannelOutputMap * _Nonnull map,
                                        n60_vd_forward_route * _Nonnull routes, uint32_t capacity);

/* Control plane (E36 S12). A session that plays to a group of DACs renders one flattened channel set, but the DAC that
 * reads the ring writes only its own channels [firstChannel, firstChannel + channelCount) of it. Keeps the routes into
 * that window, renumbered from 0, and drops the rest (in place, order kept). Returns the new count. */
uint32_t n60_vd_forward_routes_window(n60_vd_forward_route * _Nonnull routes, uint32_t count,
                                      uint32_t firstChannel, uint32_t channelCount);

/* Realtime. Zeroes frames [firstFrame, firstFrame + frames) of every output buffer, then writes each route: the ring
 * sample times the route weight times the slewed gain (same slew as n60_vd_forward_mix). Routes to a channel the buffers
 * do not have, from a ring channel past `inChannels`, or into a buffer too short for the block, are skipped. `target` is
 * clamped to 0..1. Returns 1 while the gain is above zero at the end of the block, else 0. */
uint32_t n60_vd_forward_mix_routed(n60_vd_forward * _Nonnull state, float target, float stepPerFrame,
                                   const float * _Nullable in, uint32_t inChannels,
                                   const n60_vd_forward_route * _Nullable routes, uint32_t routeCount,
                                   const N60OutputBuffer * _Nullable buffers, uint32_t bufferCount,
                                   uint32_t firstFrame, uint32_t frames);

#ifdef __cplusplus
}
#endif

#endif
