/*
 * libn60core surround from two speakers (E35 S3 part 5, G6; design note "Surround from two speakers" in
 * docs/epics/E35.md).
 *
 * A 5.1 or 7.1 programme is rendered to two ear signals by the E13 virtual-speaker renderer (the graph's BINAURAL
 * stage, built by n60_layout_graph_build in N60_MODE_BINAURAL with a fixed head) where the E25 fold-down would
 * otherwise fold it to two speaker feeds. The two ear signals then reach the speakers through the session's CROSSTALK
 * stage (n60/xtc.h, graph ABI v58), which makes each ear signal arrive mostly at its own ear. This object is only the
 * first half: it takes the place of n60_fold_down_process on the capture side and writes interleaved L,R pairs, so
 * the stereo output graph and its canceller are unchanged.
 *
 * Owner decisions (E35, 17 Nov and 5 Dec 2026): the responses come from an imported SOFA set or an in-ear capture;
 * the generic rigid-sphere model is never used here (the host refuses it); there is no head following (a fixed head,
 * one orientation; head following is V2-28); the canceller's regularisation is the constant design value and is never
 * tied to the volume. Nothing here involves a microphone, so there is no arm.
 *
 * Realtime documentation (docs/REALTIME_RULES.md):
 *  - Allocation: n60_xtc_surround_create allocates everything (the graph and two planar scratch blocks) on a control
 *    thread. n60_xtc_surround_process allocates nothing and takes no lock.
 *  - Synchronisation: none. One thread processes; the host installs the object before IO starts and frees it after IO
 *    stops (the capture fold's contract).
 *  - Latency: n60_xtc_surround_latency_frames (the BINAURAL stage's 128 frames plus the profile's declared latency).
 *  - Sample rate: fixed at create; the responses must already be at that rate. Valid at every rate to 384 kHz (the
 *    late tail runs at most at N60_GRAPH_BINAURAL_TAIL_MAX_RATE inside the stage).
 *  - Channels: 3..N60_XTC_SURROUND_MAX_CHANNELS programme channels in, two out.
 *  - Reset: none. The host builds a new renderer for every capture session, so each starts from silence.
 */
#ifndef N60_XTC_SURROUND_H
#define N60_XTC_SURROUND_H

#include <stdint.h>

#include "n60/fold.h"
#include "n60/graph.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_XTC_SURROUND_ABI_VERSION 1u
#define N60_XTC_SURROUND_MAX_CHANNELS N60_FOLD_MAX_CHANNELS
/* The chunk n60_xtc_surround_process hands the graph when max_block_frames is 0. */
#define N60_XTC_SURROUND_DEFAULT_BLOCK 1024u

typedef struct n60_xtc_surround_options {
    uint32_t struct_size;            /* sizeof(n60_xtc_surround_options) */
    uint32_t max_block_frames;       /* frames per graph call (0 = N60_XTC_SURROUND_DEFAULT_BLOCK; at most 16384) */
    double sample_rate;              /* 8 kHz .. 384 kHz */
    const n60_layout *layout;        /* the programme layout, 3..N60_XTC_SURROUND_MAX_CHANNELS channels */
    /* Fixed head: orientations 1, elevations 0, wrap 0 (anything else is refused). The responses are copied. */
    const n60_binaural_profile *profile;
    /* Layout channel c reads programme input source_channel[c] of n60_xtc_surround_process (each below
     * input_channel_count and used once). NULL: layout channel c reads input c. */
    const uint32_t *source_channel;
    uint32_t input_channel_count;    /* channels the capture delivers; 0 = layout channel count */
    uint32_t peak_safe;              /* 1: scale the programme so that no input within full scale can exceed it */
    uint32_t reserved;               /* must be 0 */
} n60_xtc_surround_options;

typedef struct n60_xtc_surround n60_xtc_surround; /* opaque */

uint32_t n60_xtc_surround_abi_version(void);

/* Control thread. Validates the options, builds the renderer and allocates everything it will need. On success
 * *out owns it; on failure *out is NULL and the status says why (BAD_ARGUMENT for the options, or the graph's own
 * validation status for the responses). */
n60_status n60_xtc_surround_create(const n60_xtc_surround_options *options, n60_xtc_surround **out);

/* Control thread, after the last process call. NULL allowed. */
void n60_xtc_surround_free(n60_xtc_surround *renderer);

/* Frames from a programme sample to the same sample in the ear signals (fixed at create). */
uint32_t n60_xtc_surround_latency_frames(const n60_xtc_surround *renderer);

/* The linear programme gain the renderer applies: 1, or with peak_safe 1 / (the larger ear's sum over every channel
 * and tap of |response|) when that sum exceeds 1. The responses' worst case, so it is a bound, not a typical figure. Above
 * N60_GRAPH_BINAURAL_TAIL_MAX_RATE the stage runs the late tail decimated; the bound still uses the undecimated tail, so
 * for that part it is approximate. */
float n60_xtc_surround_gain(const n60_xtc_surround *renderer);

/* Realtime thread. Renders `frames` frames (any count; the renderer works in chunks of max_block_frames). channels[c]
 * points at the first sample of programme input c and strides[c] is the distance in floats between its frames, for
 * input_channel_count inputs (the n60_fold_down_process convention). out receives 2 * frames floats, interleaved left
 * ear, right ear. A NULL renderer or argument, or a graph error, writes silence. */
void n60_xtc_surround_process(n60_xtc_surround *renderer, const float *const *channels, const uint32_t *strides,
                              uint32_t frames, float *out) N60_FOLD_PROCESS_EFFECTS;

#ifdef __cplusplus
}
#endif

#endif
