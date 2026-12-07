#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "n60/live_nchannel_render_graph.h"

extern "C" {

bool N60LiveNChannelLayoutsEqual(
    const N60ProgramChannelLayout * _Nullable lhs,
    const N60ProgramChannelLayout * _Nullable rhs
) {
    return N60ProgramChannelLayoutsEqual(lhs, rhs);
}

bool N60LiveNChannelOutputMapCompile(
    N60ProgramChannelLayout programLayout,
    uint32_t physicalChannelCount,
    const uint32_t * _Nonnull physicalChannelForProgram,
    bool bassManagementEnabled,
    uint32_t subwooferCount,
    const uint32_t * _Nullable physicalChannelForSubwoofer,
    N60LiveNChannelOutputMap * _Nonnull mapOut
) {
    if (mapOut == NULL
        || physicalChannelForProgram == NULL
        || !N60ProgramChannelLayoutIsValid(&programLayout)
        || physicalChannelCount == 0u
        || physicalChannelCount > N60_LIVE_MAX_SEMANTIC_PHYSICAL_CHANNELS
        || subwooferCount > N60_MAX_SUBWOOFER_OUTPUTS) {
        return false;
    }
    if (bassManagementEnabled) {
        if (subwooferCount == 0u || physicalChannelForSubwoofer == NULL) return false;
    } else if (subwooferCount != 0u) {
        return false;
    }

    N60LiveNChannelOutputMap result = {};
    result.physicalChannelCount = physicalChannelCount;
    result.programLayout = programLayout;
    result.bassManagementEnabled = bassManagementEnabled;
    result.subwooferCount = subwooferCount;
    for (uint32_t channel = 0; channel < N60_MAX_PROGRAM_CHANNELS; ++channel) {
        result.physicalChannelForProgram[channel] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }
    for (uint32_t sub = 0; sub < N60_MAX_SUBWOOFER_OUTPUTS; ++sub) {
        result.physicalChannelForSubwoofer[sub] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }

    bool used[N60_LIVE_MAX_PHYSICAL_CHANNELS] = {false};
    for (uint32_t program = 0; program < programLayout.channelCount; ++program) {
        const N60ProgramChannelRole role = programLayout.channels[program];
        const uint32_t physical = physicalChannelForProgram[program];
        if (bassManagementEnabled && role == N60ProgramChannelRoleLowFrequencyEffects) {
            if (physical != N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED) return false;
            continue;
        }
        if (physical == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED
            || physical >= physicalChannelCount
            || used[physical]) {
            return false;
        }
        used[physical] = true;
        result.physicalChannelForProgram[program] = physical;
    }

    if (bassManagementEnabled) {
        for (uint32_t sub = 0; sub < subwooferCount; ++sub) {
            const uint32_t physical = physicalChannelForSubwoofer[sub];
            if (physical == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED
                || physical >= physicalChannelCount
                || used[physical]) {
                return false;
            }
            used[physical] = true;
            result.physicalChannelForSubwoofer[sub] = physical;
        }
    }

    result.valid = true;
    *mapOut = result;
    return true;
}

bool N60LiveNChannelOutputMapCompileRouted(
    N60ProgramChannelLayout programLayout,
    uint32_t physicalChannelCount,
    uint32_t routedLaneCount,
    const uint32_t * _Nonnull physicalChannelForRoutedLane,
    N60LiveNChannelOutputMap * _Nonnull mapOut
) {
    if (mapOut == NULL
        || physicalChannelForRoutedLane == NULL
        || !N60ProgramChannelLayoutIsValid(&programLayout)
        || physicalChannelCount == 0u
        || physicalChannelCount > N60_LIVE_MAX_PHYSICAL_CHANNELS
        || routedLaneCount == 0u
        || routedLaneCount > physicalChannelCount) {
        return false;
    }
    N60LiveNChannelOutputMap result = {};
    result.physicalChannelCount = physicalChannelCount;
    result.programLayout = programLayout;
    for (uint32_t channel = 0; channel < N60_MAX_PROGRAM_CHANNELS; ++channel) {
        result.physicalChannelForProgram[channel] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }
    for (uint32_t sub = 0; sub < N60_MAX_SUBWOOFER_OUTPUTS; ++sub) {
        result.physicalChannelForSubwoofer[sub] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }
    bool used[N60_LIVE_MAX_PHYSICAL_CHANNELS] = {false};
    result.routedLaneCount = routedLaneCount;
    for (uint32_t lane = 0; lane < routedLaneCount; ++lane) {
        const uint32_t physical = physicalChannelForRoutedLane[lane];
        if (physical >= physicalChannelCount || used[physical]) return false;
        used[physical] = true;
        result.physicalChannelForRoutedLane[lane] = physical;
    }
    for (uint32_t lane = 0; lane < N60_LIVE_MAX_PHYSICAL_CHANNELS; ++lane) {
        result.routedLaneProgramChannel[lane] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }
    result.valid = true;
    *mapOut = result;
    return true;
}

bool N60LiveNChannelOutputMapSetRoutedLaneProgram(
    N60LiveNChannelOutputMap * _Nonnull map,
    uint32_t laneCount,
    const uint32_t * _Nonnull programChannelForLane
) {
    if (map == NULL || programChannelForLane == NULL || !map->valid || map->routedLaneCount == 0u
        || laneCount != map->routedLaneCount) {
        return false;
    }
    for (uint32_t lane = 0; lane < laneCount; ++lane) {
        const uint32_t program = programChannelForLane[lane];
        if (program != N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED && program >= map->programLayout.channelCount) return false;
    }
    for (uint32_t lane = 0; lane < laneCount; ++lane) map->routedLaneProgramChannel[lane] = programChannelForLane[lane];
    return true;
}

bool N60LiveNChannelOutputMapSetRoutedLaneSub(
    N60LiveNChannelOutputMap * _Nonnull map,
    uint32_t laneCount,
    const uint8_t * _Nonnull isSubForLane
) {
    if (map == NULL || isSubForLane == NULL || !map->valid || map->routedLaneCount == 0u
        || laneCount != map->routedLaneCount) {
        return false;
    }
    for (uint32_t lane = 0; lane < laneCount; ++lane) map->routedLaneIsSub[lane] = isSubForLane[lane] != 0u ? 1u : 0u;
    return true;
}

bool N60LiveNChannelOutputMapRoutedHasProgramLane(const N60LiveNChannelOutputMap * _Nonnull map) {
    if (map == NULL || map->routedLaneCount == 0u) return false;
    for (uint32_t lane = 0; lane < map->routedLaneCount; ++lane) {
        if (map->routedLaneProgramChannel[lane] != N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED) return true;
    }
    return false;
}

bool N60LiveNChannelOutputMapCompileGraphSubs(
    N60ProgramChannelLayout programLayout,
    uint32_t physicalChannelCount,
    const uint32_t * _Nonnull physicalChannelForProgram,
    uint32_t subwooferCount,
    const uint32_t * _Nonnull physicalChannelForSubLane,
    N60LiveNChannelOutputMap * _Nonnull mapOut
) {
    if (mapOut == NULL
        || physicalChannelForProgram == NULL
        || physicalChannelForSubLane == NULL
        || !N60ProgramChannelLayoutIsValid(&programLayout)
        || physicalChannelCount == 0u
        || physicalChannelCount > N60_LIVE_MAX_PHYSICAL_CHANNELS
        || subwooferCount <= N60_MAX_SUBWOOFER_OUTPUTS
        || subwooferCount > N60_LIVE_MAX_GRAPH_SUBWOOFERS) {
        return false;
    }
    N60LiveNChannelOutputMap result = {};
    result.physicalChannelCount = physicalChannelCount;
    result.programLayout = programLayout;
    result.graphSubLaneCount = subwooferCount;
    for (uint32_t channel = 0; channel < N60_MAX_PROGRAM_CHANNELS; ++channel) {
        result.physicalChannelForProgram[channel] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }
    for (uint32_t sub = 0; sub < N60_MAX_SUBWOOFER_OUTPUTS; ++sub) {
        result.physicalChannelForSubwoofer[sub] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }
    for (uint32_t sub = 0; sub < N60_LIVE_MAX_GRAPH_SUBWOOFERS; ++sub) {
        result.physicalChannelForGraphSub[sub] = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
    }
    bool used[N60_LIVE_MAX_PHYSICAL_CHANNELS] = {false};
    for (uint32_t program = 0; program < programLayout.channelCount; ++program) {
        const uint32_t physical = physicalChannelForProgram[program];
        if (programLayout.channels[program] == N60ProgramChannelRoleLowFrequencyEffects) {
            if (physical != N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED) return false;
            continue;
        }
        if (physical >= physicalChannelCount || used[physical]) return false;
        used[physical] = true;
        result.physicalChannelForProgram[program] = physical;
    }
    for (uint32_t sub = 0; sub < subwooferCount; ++sub) {
        const uint32_t physical = physicalChannelForSubLane[sub];
        if (physical >= physicalChannelCount || used[physical]) return false;
        used[physical] = true;
        result.physicalChannelForGraphSub[sub] = physical;
    }
    result.valid = true;
    *mapOut = result;
    return true;
}

bool N60LiveNChannelOutputMapIsValid(
    const N60LiveNChannelOutputMap * _Nullable map
) {
    if (map == NULL || !map->valid) return false;
    if (map->routedLaneCount > 0u) {
        N60LiveNChannelOutputMap routed = {};
        return !map->bassManagementEnabled
            && map->subwooferCount == 0u
            && N60LiveNChannelOutputMapCompileRouted(
                map->programLayout, map->physicalChannelCount, map->routedLaneCount,
                map->physicalChannelForRoutedLane, &routed);
    }
    if (map->graphSubLaneCount > 0u) {
        N60LiveNChannelOutputMap lanes = {};
        return !map->bassManagementEnabled
            && map->subwooferCount == 0u
            && N60LiveNChannelOutputMapCompileGraphSubs(
                map->programLayout, map->physicalChannelCount, map->physicalChannelForProgram,
                map->graphSubLaneCount, map->physicalChannelForGraphSub, &lanes);
    }
    N60LiveNChannelOutputMap copy = {};
    return N60LiveNChannelOutputMapCompile(
        map->programLayout,
        map->physicalChannelCount,
        map->physicalChannelForProgram,
        map->bassManagementEnabled,
        map->subwooferCount,
        map->bassManagementEnabled ? map->physicalChannelForSubwoofer : NULL,
        &copy
    );
}

bool N60LiveNChannelProgramFIRGraphStateIsValid(
    const N60LiveNChannelRenderGraph * _Nullable graph
) {
    if (graph == NULL) return false;
    if (!graph->programFIREnabled) {
        return !graph->programFIR.prepared
            && graph->programFIR.activeChannelMask == 0u;
    }

    const N60ProgramFIRProgramInfo info = graph->programFIR;
    if (!N60ProgramFIRProgramInfoIsValid(info)
        || info.channelCount != graph->programLayout.channelCount) {
        return false;
    }

    const uint64_t upstream64 =
        (uint64_t)info.engineLatencyFrames
        + (uint64_t)info.declaredLatencyFrames;
    if (upstream64 > N60_PROGRAM_LANE_MAX_DELAY_FRAMES) {
        return false;
    }
    const uint32_t upstream = (uint32_t)upstream64;

    for (uint32_t channel = 0u;
         channel < graph->programLayout.channelCount;
         ++channel) {
        const bool active =
            (info.activeChannelMask & (1u << channel)) != 0u;
        if (active
            && graph->programLayout.channels[channel]
                == N60ProgramChannelRoleLowFrequencyEffects) {
            return false;
        }
        const uint32_t expected = active ? upstream : 0u;
        if (graph->laneGraph.lanes[channel]
                .upstreamProcessingLatencyFrames != expected) {
            return false;
        }
    }
    return true;
}

// The candidate is edited in place; the caller commits it only on true.
static bool setProgramFIRInfoInto(
    N60LiveNChannelRenderGraph &candidate,
    N60ProgramFIRProgramInfo info,
    bool enabled
) {
    N60ProgramLaneGraphSnapshot &lanes = candidate.laneGraph;

    if (!enabled) {
        for (uint32_t channel = 0u;
             channel < candidate.programLayout.channelCount;
             ++channel) {
            if (!N60ProgramLaneGraphSetUpstreamProcessingLatency(
                    &lanes, channel, 0u)) {
                return false;
            }
        }
        if (!N60ProgramLaneGraphFinalize(&lanes)) return false;
        candidate.programFIREnabled = false;
        candidate.programFIR = N60ProgramFIRProgramInfo{};
        if (!N60LiveNChannelProgramFIRGraphStateIsValid(&candidate)) {
            return false;
        }
        return true;
    }

    if (!N60ProgramFIRProgramInfoIsValid(info)
        || info.channelCount != candidate.programLayout.channelCount) {
        return false;
    }
    const uint64_t upstream64 =
        (uint64_t)info.engineLatencyFrames
        + (uint64_t)info.declaredLatencyFrames;
    if (upstream64 > N60_PROGRAM_LANE_MAX_DELAY_FRAMES) {
        return false;
    }
    const uint32_t upstream = (uint32_t)upstream64;

    for (uint32_t channel = 0u;
         channel < candidate.programLayout.channelCount;
         ++channel) {
        const bool active =
            (info.activeChannelMask & (1u << channel)) != 0u;
        if (active
            && candidate.programLayout.channels[channel]
                == N60ProgramChannelRoleLowFrequencyEffects) {
            return false;
        }
        if (!N60ProgramLaneGraphSetUpstreamProcessingLatency(
                &lanes,
                channel,
                active ? upstream : 0u)) {
            return false;
        }
    }
    if (!N60ProgramLaneGraphFinalize(&lanes)) return false;

    candidate.programFIREnabled = true;
    candidate.programFIR = info;
    if (!N60LiveNChannelProgramFIRGraphStateIsValid(&candidate)) {
        return false;
    }
    return true;
}

/// The candidate graph (about 73 KB) is a heap copy, never a stack value (E23 G114). Control plane only: allocates.
/// Failure leaves `graph` unchanged.
bool N60LiveNChannelRenderGraphSetProgramFIRInfo(
    N60LiveNChannelRenderGraph * _Nonnull graph,
    N60ProgramFIRProgramInfo info,
    bool enabled
) {
    if (graph == NULL
        || !N60ProgramChannelLayoutIsValid(&graph->programLayout)) {
        return false;
    }
    N60LiveNChannelRenderGraph *candidate =
        static_cast<N60LiveNChannelRenderGraph *>(malloc(sizeof(N60LiveNChannelRenderGraph)));
    if (candidate == NULL) return false;
    memcpy(candidate, graph, sizeof(N60LiveNChannelRenderGraph));
    const bool ok = setProgramFIRInfoInto(*candidate, info, enabled);
    if (ok) memcpy(graph, candidate, sizeof(N60LiveNChannelRenderGraph));
    free(candidate);
    return ok;
}

bool N60LiveNChannelRenderGraphIsValid(
    const N60LiveNChannelRenderGraph * _Nullable graph
) {
    if (graph == NULL
        || !isfinite(graph->sampleRate)
        || graph->sampleRate <= 0.0
        || !N60ProgramChannelLayoutIsValid(&graph->programLayout)
        || !N60ProgramLaneGraphIsValid(&graph->laneGraph)
        || !N60LiveNChannelProgramFIRGraphStateIsValid(graph)
        || !N60LiveNChannelOutputMapIsValid(&graph->outputMap)
        || fabs(graph->laneGraph.sampleRate - graph->sampleRate) >= 0.5
        || !N60LiveNChannelLayoutsEqual(&graph->programLayout, &graph->laneGraph.layout)
        || !N60LiveNChannelLayoutsEqual(&graph->programLayout, &graph->outputMap.programLayout)
        || graph->bassManagementEnabled != graph->outputMap.bassManagementEnabled) {
        return false;
    }

    if (!graph->bassManagementEnabled) {
        return graph->outputMap.subwooferCount == 0u;
    }

    return N60MultichannelBassManagementSnapshotIsValid(&graph->bassManagement)
        && fabs(graph->bassManagement.sampleRate - graph->sampleRate) < 0.5
        && N60LiveNChannelLayoutsEqual(
            &graph->programLayout,
            &graph->bassManagement.programLayout
        )
        && graph->bassManagement.subwooferCount == graph->outputMap.subwooferCount;
}

uint64_t N60LiveNChannelRenderGraphLatencyFrames(
    const N60LiveNChannelRenderGraph * _Nullable graph
) {
    if (graph == NULL || !N60LiveNChannelRenderGraphIsValid(graph)) return 0u;

    uint64_t maximumProgramDelay = 0u;
    for (uint32_t channel = 0; channel < graph->programLayout.channelCount; ++channel) {
        const uint64_t upstream =
            (uint64_t)graph->laneGraph.lanes[channel]
                .upstreamProcessingLatencyFrames;
        const uint64_t laneDelay =
            (uint64_t)N60ProgramLaneGraphEffectiveDelayFrames(
                &graph->laneGraph, channel
            );
        const uint64_t delay = upstream + laneDelay;
        if (delay > maximumProgramDelay) maximumProgramDelay = delay;
    }

    uint64_t maximumSubwooferDelay = 0u;
    if (graph->bassManagementEnabled) {
        for (uint32_t sub = 0; sub < graph->bassManagement.subwooferCount; ++sub) {
            const uint64_t delay = (uint64_t)graph->bassManagement.subwoofers[sub].delayFrames;
            if (delay > maximumSubwooferDelay) maximumSubwooferDelay = delay;
        }
    }
    return maximumProgramDelay + maximumSubwooferDelay;
}

bool N60LiveNChannelRenderGraphFinishInPlace(
    N60LiveNChannelRenderGraph * _Nonnull graph,
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    bool bassManagementEnabled,
    const N60LiveNChannelOutputMap * _Nonnull outputMap
) {
    if (graph == NULL || outputMap == NULL) return false;
    graph->sampleRate = sampleRate;
    graph->programLayout = programLayout;
    graph->bassManagementEnabled = bassManagementEnabled;
    if (!bassManagementEnabled) memset(&graph->bassManagement, 0, sizeof(graph->bassManagement));
    graph->outputMap = *outputMap;
    graph->programFIREnabled = false;
    memset(&graph->programFIR, 0, sizeof(graph->programFIR));
    return N60LiveNChannelRenderGraphIsValid(graph);
}

bool N60LiveNChannelRenderGraphMake(
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    N60ProgramLaneGraphSnapshot laneGraph,
    bool bassManagementEnabled,
    N60MultichannelBassManagementSnapshot bassManagement,
    N60LiveNChannelOutputMap outputMap,
    N60LiveNChannelRenderGraph * _Nonnull graphOut
) {
    if (graphOut == NULL) return false;
    N60LiveNChannelRenderGraph graph = {};
    graph.sampleRate = sampleRate;
    graph.programLayout = programLayout;
    graph.laneGraph = laneGraph;
    graph.bassManagementEnabled = bassManagementEnabled;
    graph.bassManagement = bassManagement;
    graph.outputMap = outputMap;
    if (!N60LiveNChannelRenderGraphIsValid(&graph)) return false;
    *graphOut = graph;
    return true;
}

}
