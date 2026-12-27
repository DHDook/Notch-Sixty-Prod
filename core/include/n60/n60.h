/*
 * libn60core umbrella header (E21 S1). Includes every domain header of the portable core and declares the one
 * call that reports their versions. Each domain keeps its own version (an analysis change never bumps the realtime
 * graph ABI); n60_core_abi lets a host check all of them, and the struct sizes, once at launch.
 * Pure C: no platform header, no Apple framework.
 */
#ifndef N60_N60_H
#define N60_N60_H

#include <stddef.h>
#include <stdint.h>

#include "n60/anc.h"
#include "n60/anc_design.h"
#include "n60/clock.h"
#include "n60/vd_ring.h"
#include "n60/vd_forward.h"
#include "n60/correct.h"
#include "n60/eqfit.h"
#include "n60/export.h"
#include "n60/fold.h"
#include "n60/head_tracking.h"
#include "n60/graph.h"
#include "n60/headroom.h"
#include "n60/hrtf.h"
#include "n60/host.h"
#include "n60/measure.h"
#include "n60/rack_level.h"
#include "n60/mimo.h"
#include "n60/resample.h"
#include "n60/roommodel.h"
#include "n60/speaker.h"
#include "n60/upmix.h"
#include "n60/xover.h"
#include "n60/xtc.h"
#include "n60/xtc_surround.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_CORE_ABI_INFO_VERSION 1u

/* What the loaded library reports. Fill structSize with sizeof(n60_core_abi_info) before the call; the library
 * writes at most that many bytes and sets structSize to the size it wrote (a smaller, older struct is fine).
 * Each *_version is the library's macro value; each *_struct is sizeof of that domain's principal struct as the
 * library was compiled, so a host compares both against its own headers. A domain without a version macro
 * reports 0. */
typedef struct n60_core_abi_info {
    uint32_t structSize;
    uint32_t infoVersion; /* N60_CORE_ABI_INFO_VERSION */
    uint32_t graphVersion;
    uint32_t measureVersion;
    uint32_t correctVersion;
    uint32_t xoverVersion;
    uint32_t headroomVersion;
    uint32_t mimoVersion;
    uint32_t foldVersion;
    uint32_t graphDescSize;     /* sizeof(n60_graph_desc) */
    uint32_t stageDescSize;     /* sizeof(n60_stage_desc) */
    uint32_t measureEssSize;    /* sizeof(n60_measure_ess_params) */
    uint32_t correctProblemSize;/* sizeof(n60_correct_problem) */
    uint32_t xoverSpecSize;     /* sizeof(n60_xover_spec) */
    uint32_t headroomPathSize;  /* sizeof(n60_headroom_path) */
    uint32_t mimoProblemSize;   /* sizeof(n60_mimo_problem) */
    uint32_t foldMatrixSize;    /* sizeof(n60_fold_matrix) */
    uint32_t eqfitVersion;      /* E33 S21, appended so earlier offsets keep their place */
    uint32_t eqfitProblemSize;  /* sizeof(n60_eqfit_problem) */
    uint32_t speakerVersion;    /* E21 S9a, appended */
    uint32_t speakerProblemSize;/* sizeof(n60_speaker_candidate_problem) */
    uint32_t ancVersion;        /* E21 S4, appended */
    uint32_t ancLaneFeedConfigSize; /* sizeof(N60AncLaneFeedConfig) */
    uint32_t ancDesignVersion;      /* E21 S10a, appended */
    uint32_t ancDesignOptionsSize;  /* sizeof(n60_anc_seat_options) */
    uint32_t vdRingVersion;         /* E36 S3, appended */
    uint32_t vdRingHeaderSize;      /* sizeof(n60_vd_ring_header) */
    uint32_t hrtfVersion;           /* E13 S11, appended */
    uint32_t hrtfModelSize;         /* sizeof(n60_hrtf_generic_model) */
    uint32_t roomModelVersion;      /* E29 S3, appended */
    uint32_t roomModelQuerySize;    /* sizeof(n60_roommodel_query) */
    uint32_t upmixVersion;          /* E14 S1, appended */
    uint32_t upmixConfigSize;       /* sizeof(n60_upmix_config) */
    uint32_t hostVersion;           /* E21 S11, appended */
    uint32_t hostBlockSize;         /* sizeof(n60_host_block) */
    uint32_t exportVersion;         /* E17 S3, appended; the export domain has no principal struct (its v2 structs are plain result records) */
    uint32_t clockVersion;          /* E37 S1, appended */
    uint32_t clockResamplerConfigSize; /* sizeof(n60_clock_resampler_config) */
    uint32_t xtcVersion;            /* E35 S1, appended */
    uint32_t xtcOptionsSize;        /* sizeof(n60_xtc_options) */
    uint32_t stageLatencySize;      /* E31 S1 (graph ABI v57), appended: sizeof(n60_stage_latency) */
    uint32_t xtcSurroundVersion;    /* E35 S3 part 5, appended */
    uint32_t xtcSurroundOptionsSize; /* sizeof(n60_xtc_surround_options) */
    uint32_t ancEchoSideResultSize;  /* E21 S15 part 3l (anc_design v4), appended: sizeof(n60_anc_echo_side_result) */
    uint32_t ancProbeResultSize;     /* sizeof(n60_anc_probe_result) */
    uint32_t ancLoopbackResultSize;  /* sizeof(n60_anc_loopback_result) */
    uint32_t ancPathBandSize;        /* sizeof(n60_anc_path_band) */
    uint32_t mimoProbeCaptureSize;   /* E21 S15 part 3m (mimo v5), appended: sizeof(n60_mimo_probe_capture) */
    uint32_t mimoSpatialStatsSize;   /* sizeof(n60_mimo_spatial_stats) */
    uint32_t headTrackingVersion;    /* E21 S16 part 2 (head tracking v1), appended */
    uint32_t headPoseSize;           /* sizeof(N60HeadPose) */
} n60_core_abi_info;

/* Returns 1 and fills info, or 0 for a null pointer or a structSize smaller than the first two fields. */
int n60_core_abi(n60_core_abi_info *info, size_t info_size);

#ifdef __cplusplus
}
#endif

#endif
