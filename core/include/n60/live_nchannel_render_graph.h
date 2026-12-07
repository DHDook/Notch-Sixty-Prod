#ifndef N60_LIVE_NCHANNEL_RENDER_GRAPH_H
#define N60_LIVE_NCHANNEL_RENDER_GRAPH_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/bass_management.h"
#include "n60/program_lane.h"
#include "n60/program_fir.h"
#include "n60/program_transport_core.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Bounded hardware-output ceiling of the graph path (E8 S4: routed sessions, up to the graph's 64 lanes).
#define N60_LIVE_MAX_PHYSICAL_CHANNELS 64u
/// A non-routed (semantic) session keeps the original ceiling: 40 leaves room for the full
/// 32-channel semantic program plus four explicit physical subwoofer outputs and margin.
#define N60_LIVE_MAX_SEMANTIC_PHYSICAL_CHANNELS 40u
#define N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED UINT32_MAX
/// E8 A3: sub lanes the graph path can drive (matches `UnifiedGraphConfiguration.maxSubwoofers`). The retired kernel
/// stays at `N60_MAX_SUBWOOFER_OUTPUTS` (4, frozen).
#define N60_LIVE_MAX_GRAPH_SUBWOOFERS 8u

typedef struct {
    bool valid;
    uint32_t physicalChannelCount;
    N60ProgramChannelLayout programLayout;
    bool bassManagementEnabled;
    uint32_t subwooferCount;
    uint32_t physicalChannelForProgram[N60_MAX_PROGRAM_CHANNELS];
    uint32_t physicalChannelForSubwoofer[N60_MAX_SUBWOOFER_OUTPUTS];
    /// E8 S4: a routed session. The graph's output lanes (the lanes after the program and sub lanes) each go to one
    /// physical channel; the program and sub entries above are all unmapped. Zero for every other session.
    uint32_t routedLaneCount;
    uint32_t physicalChannelForRoutedLane[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    /// E28 S9: the program role (index into the program layout) whose full-range signal output lane i carries, or
    /// `N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED` (sub lanes, matrix-only lanes). Loudness metering only: the render never
    /// reads it. A role's lanes (the ways of one speaker) are summed to measure that role as heard.
    uint32_t routedLaneProgramChannel[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    /// E9 S10b: nonzero when output lane i is driven by a sub-sourced speaker (a subwoofer way). Loudness metering only:
    /// the render never reads it. Each such lane is one sub feed in the Output loudness plane.
    uint8_t routedLaneIsSub[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    /// E8 A3: a non-routed graph session with 5 to 8 subs. Graph sub lane i (after the program lanes) goes to
    /// `physicalChannelForGraphSub[i]`. The legacy fields above hold no subs (`bassManagementEnabled` false,
    /// `subwooferCount` 0): the legacy kernel cannot render this map and the bridge silences it without a graph.
    uint32_t graphSubLaneCount;
    uint32_t physicalChannelForGraphSub[N60_LIVE_MAX_GRAPH_SUBWOOFERS];
} N60LiveNChannelOutputMap;

typedef struct {
    double sampleRate;
    N60ProgramChannelLayout programLayout;
    bool programFIREnabled;
    N60ProgramFIRProgramInfo programFIR;
    N60ProgramLaneGraphSnapshot laneGraph;
    bool bassManagementEnabled;
    N60MultichannelBassManagementSnapshot bassManagement;
    N60LiveNChannelOutputMap outputMap;
} N60LiveNChannelRenderGraph;

typedef struct {
    uint32_t physicalChannelCount;
    float values[N60_LIVE_MAX_PHYSICAL_CHANNELS];
} N60LiveNChannelPhysicalFrame;

bool N60LiveNChannelLayoutsEqual(
    const N60ProgramChannelLayout * _Nullable lhs,
    const N60ProgramChannelLayout * _Nullable rhs
);

bool N60LiveNChannelOutputMapCompile(
    N60ProgramChannelLayout programLayout,
    uint32_t physicalChannelCount,
    const uint32_t * _Nonnull physicalChannelForProgram,
    bool bassManagementEnabled,
    uint32_t subwooferCount,
    const uint32_t * _Nullable physicalChannelForSubwoofer,
    N60LiveNChannelOutputMap * _Nonnull mapOut
);

bool N60LiveNChannelOutputMapCompileRouted(
    N60ProgramChannelLayout programLayout,
    uint32_t physicalChannelCount,
    uint32_t routedLaneCount,
    const uint32_t * _Nonnull physicalChannelForRoutedLane,
    N60LiveNChannelOutputMap * _Nonnull mapOut
);

bool N60LiveNChannelOutputMapSetRoutedLaneProgram(
    N60LiveNChannelOutputMap * _Nonnull map,
    uint32_t laneCount,
    const uint32_t * _Nonnull programChannelForLane
);

bool N60LiveNChannelOutputMapSetRoutedLaneSub(
    N60LiveNChannelOutputMap * _Nonnull map,
    uint32_t laneCount,
    const uint8_t * _Nonnull isSubForLane
);

bool N60LiveNChannelOutputMapRoutedHasProgramLane(const N60LiveNChannelOutputMap * _Nonnull map);

bool N60LiveNChannelOutputMapCompileGraphSubs(
    N60ProgramChannelLayout programLayout,
    uint32_t physicalChannelCount,
    const uint32_t * _Nonnull physicalChannelForProgram,
    uint32_t subwooferCount,
    const uint32_t * _Nonnull physicalChannelForSubLane,
    N60LiveNChannelOutputMap * _Nonnull mapOut
);

bool N60LiveNChannelOutputMapIsValid(
    const N60LiveNChannelOutputMap * _Nullable map
);

bool N60LiveNChannelProgramFIRGraphStateIsValid(
    const N60LiveNChannelRenderGraph * _Nullable graph
);

/// Control plane only (never from an audio callback): allocates one candidate graph on the heap (E23 G114) and frees it
/// before returning. On failure `graph` is left unchanged.
bool N60LiveNChannelRenderGraphSetProgramFIRInfo(
    N60LiveNChannelRenderGraph * _Nonnull graph,
    N60ProgramFIRProgramInfo info,
    bool enabled
);

bool N60LiveNChannelRenderGraphIsValid(
    const N60LiveNChannelRenderGraph * _Nullable graph
);

uint64_t N60LiveNChannelRenderGraphLatencyFrames(
    const N60LiveNChannelRenderGraph * _Nullable graph
);

bool N60LiveNChannelRenderGraphMake(
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    N60ProgramLaneGraphSnapshot laneGraph,
    bool bassManagementEnabled,
    N60MultichannelBassManagementSnapshot bassManagement,
    N60LiveNChannelOutputMap outputMap,
    N60LiveNChannelRenderGraph * _Nonnull graphOut
);

/// As `N60LiveNChannelRenderGraphMake` for a graph whose `laneGraph` and (when enabled) `bassManagement` the caller has
/// already filled in place (E23 G114: these snapshots are large; no copy on the caller's stack). Sets the remaining
/// fields, clears the program FIR state and validates. On false the graph is invalid and must be discarded.
/// Control plane; no allocation.
bool N60LiveNChannelRenderGraphFinishInPlace(
    N60LiveNChannelRenderGraph * _Nonnull graph,
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    bool bassManagementEnabled,
    const N60LiveNChannelOutputMap * _Nonnull outputMap
);

#ifdef __cplusplus
}
#endif

#endif
