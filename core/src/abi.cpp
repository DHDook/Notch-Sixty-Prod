// E21 S1: n60_core_abi (n60/n60.h). Reports each domain header's version and principal struct sizes.
#include "n60/n60.h"

#include <string.h>

// E21 S4: the realtime ANC domain version (n60/anc.h).
extern "C" uint32_t n60_anc_abi_version(void) { return N60_ANC_ABI_VERSION; }

extern "C" int n60_core_abi(n60_core_abi_info *info, size_t info_size) {
    if (info == nullptr || info_size < 2 * sizeof(uint32_t)) return 0;
    n60_core_abi_info out;
    memset(&out, 0, sizeof out);
    out.infoVersion = N60_CORE_ABI_INFO_VERSION;
    out.graphVersion = n60_graph_abi_version();
    out.measureVersion = n60_measure_abi_version();
    out.correctVersion = n60_correct_abi_version();
    out.xoverVersion = n60_xover_abi_version();
    out.headroomVersion = n60_headroom_abi_version();
    out.mimoVersion = n60_mimo_abi_version();
    out.foldVersion = N60_FOLD_ABI_VERSION;
    out.graphDescSize = static_cast<uint32_t>(sizeof(n60_graph_desc));
    out.stageDescSize = static_cast<uint32_t>(sizeof(n60_stage_desc));
    out.measureEssSize = static_cast<uint32_t>(sizeof(n60_measure_ess_params));
    out.correctProblemSize = static_cast<uint32_t>(sizeof(n60_correct_problem));
    out.xoverSpecSize = static_cast<uint32_t>(sizeof(n60_xover_spec));
    out.headroomPathSize = static_cast<uint32_t>(sizeof(n60_headroom_path));
    out.mimoProblemSize = static_cast<uint32_t>(sizeof(n60_mimo_problem));
    out.foldMatrixSize = static_cast<uint32_t>(sizeof(n60_fold_matrix));
    out.eqfitVersion = n60_eqfit_abi_version();
    out.eqfitProblemSize = static_cast<uint32_t>(sizeof(n60_eqfit_problem));
    out.speakerVersion = n60_speaker_abi_version();
    out.speakerProblemSize = static_cast<uint32_t>(sizeof(n60_speaker_candidate_problem));
    out.ancVersion = n60_anc_abi_version();
    out.ancLaneFeedConfigSize = static_cast<uint32_t>(sizeof(N60AncLaneFeedConfig));
    out.ancDesignVersion = n60_anc_design_abi_version();
    out.ancDesignOptionsSize = static_cast<uint32_t>(sizeof(n60_anc_seat_options));
    out.vdRingVersion = n60_vd_ring_abi_version();
    out.vdRingHeaderSize = static_cast<uint32_t>(sizeof(n60_vd_ring_header));
    out.hrtfVersion = n60_hrtf_abi_version();
    out.hrtfModelSize = static_cast<uint32_t>(sizeof(n60_hrtf_generic_model));
    out.roomModelVersion = n60_roommodel_abi_version();
    out.roomModelQuerySize = static_cast<uint32_t>(sizeof(n60_roommodel_query));
    out.upmixVersion = n60_upmix_abi_version();
    out.upmixConfigSize = static_cast<uint32_t>(sizeof(n60_upmix_config));
    out.hostVersion = N60_HOST_ABI_VERSION;
    out.hostBlockSize = static_cast<uint32_t>(sizeof(n60_host_block));
    out.exportVersion = n60_export_abi_version();
    out.clockVersion = n60_clock_abi_version();
    out.clockResamplerConfigSize = static_cast<uint32_t>(sizeof(n60_clock_resampler_config));
    out.xtcVersion = n60_xtc_abi_version();
    out.xtcOptionsSize = static_cast<uint32_t>(sizeof(n60_xtc_options));
    out.stageLatencySize = static_cast<uint32_t>(sizeof(n60_stage_latency));
    out.xtcSurroundVersion = n60_xtc_surround_abi_version();
    out.xtcSurroundOptionsSize = static_cast<uint32_t>(sizeof(n60_xtc_surround_options));
    out.ancEchoSideResultSize = static_cast<uint32_t>(sizeof(n60_anc_echo_side_result));
    out.ancProbeResultSize = static_cast<uint32_t>(sizeof(n60_anc_probe_result));
    out.ancLoopbackResultSize = static_cast<uint32_t>(sizeof(n60_anc_loopback_result));
    out.ancPathBandSize = static_cast<uint32_t>(sizeof(n60_anc_path_band));
    out.mimoProbeCaptureSize = static_cast<uint32_t>(sizeof(n60_mimo_probe_capture));
    out.mimoSpatialStatsSize = static_cast<uint32_t>(sizeof(n60_mimo_spatial_stats));
    out.headTrackingVersion = N60_HEAD_TRACKING_ABI_VERSION;
    out.headPoseSize = static_cast<uint32_t>(sizeof(N60HeadPose));
    const size_t n = info_size < sizeof out ? info_size : sizeof out;
    out.structSize = static_cast<uint32_t>(n);
    memcpy(info, &out, n);
    return 1;
}
