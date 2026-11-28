/* E23 K1b: the unified graph is the bridge's only renderer, so a bridge harness attaches one. This builds a stage-less
 * stereo graph (unity: input copied to output) and attaches it. The graph is leaked on purpose; a harness is one process. */
#ifndef N60_CI_BRIDGE_GRAPH_ATTACH_H
#define N60_CI_BRIDGE_GRAPH_ATTACH_H

#include <string.h>

#include "N60RealtimeAudioBridge.h"
#include "n60/graph.h"

static inline n60_graph *n60AttachUnityGraph(N60RealtimeAudioBridge *bridge, double rate, uint32_t maxFrames) {
    n60_graph_desc d;
    memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = maxFrames;
    d.inputChannels = d.outputChannels = 2;
    n60_graph *graph = NULL;
    if (n60_graph_build(&d, &graph) != N60_STATUS_OK || graph == NULL) return NULL;
    if (!N60RealtimeAudioBridgeSetUnifiedGraph(bridge, graph, maxFrames, rate)) return NULL;
    return graph;
}

#endif
