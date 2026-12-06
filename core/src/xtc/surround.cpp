// E35 S3 part 5 (G6): surround from two speakers, the capture-side half. See n60/xtc_surround.h for the contract and
// the realtime notes. The renderer is the graph's own BINAURAL stage (n60_layout_graph_build, N60_MODE_BINAURAL, fixed
// head), so the virtual speakers sound exactly as they do on headphones; this file adds only the channel gather, the
// chunking and the peak-safe gain.
#include "n60/xtc_surround.h"

#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <new>

struct n60_xtc_surround {
    n60_graph *graph = nullptr;
    uint32_t channels = 0;       // layout channels (graph lanes in and out)
    uint32_t inputs = 0;         // capture channels
    uint32_t block = 0;          // frames per graph call
    uint32_t latency = 0;
    float gain = 1.0f;
    uint32_t source[N60_XTC_SURROUND_MAX_CHANNELS] = {};
    float *scratch = nullptr;    // channels * block floats, lane-major
    float *lanes[N60_XTC_SURROUND_MAX_CHANNELS] = {};
};

namespace {

constexpr uint32_t kMaxBlock = 16384u;

// The larger ear's sum over every channel and tap of |response| (early and tail). An equal-ear channel is the average
// of its two responses in the stage; the larger of the two bounds it.
double worstEarL1(const n60_binaural_profile &p, uint32_t channels) {
    double ear[2] = {0.0, 0.0};
    for (uint32_t c = 0; c < channels; ++c) {
        double own[2] = {0.0, 0.0};
        for (uint32_t e = 0; e < 2u; ++e) {
            const float *early = p.responses + (static_cast<size_t>(c) * 2u + e) * p.taps;
            for (uint32_t t = 0; t < p.taps; ++t) own[e] += std::fabs(static_cast<double>(early[t]));
            if (p.tailTaps > 0u && p.tailResponses != nullptr) {
                const float *tail = p.tailResponses + (static_cast<size_t>(c) * 2u + e) * p.tailTaps;
                for (uint32_t t = 0; t < p.tailTaps; ++t) own[e] += std::fabs(static_cast<double>(tail[t]));
            }
        }
        if (p.equalEarChannel >= 0 && static_cast<uint32_t>(p.equalEarChannel) == c) {
            const double m = own[0] > own[1] ? own[0] : own[1];
            own[0] = own[1] = m;
        }
        ear[0] += own[0];
        ear[1] += own[1];
    }
    return ear[0] > ear[1] ? ear[0] : ear[1];
}

bool finite(const float *v, size_t n) {
    for (size_t i = 0; i < n; ++i) {
        if (!std::isfinite(v[i])) return false;
    }
    return true;
}

}  // namespace

extern "C" {

uint32_t n60_xtc_surround_abi_version(void) { return N60_XTC_SURROUND_ABI_VERSION; }

n60_status n60_xtc_surround_create(const n60_xtc_surround_options *options, n60_xtc_surround **out) {
    if (out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    *out = nullptr;
    if (options == nullptr || options->struct_size < sizeof(n60_xtc_surround_options) || options->reserved != 0u)
        return N60_STATUS_BAD_ARGUMENT;
    const n60_xtc_surround_options &o = *options;
    if (!std::isfinite(o.sample_rate) || o.sample_rate < 8000.0 || o.sample_rate > 384000.0) return N60_STATUS_BAD_ARGUMENT;
    if (o.layout == nullptr || o.profile == nullptr || o.peak_safe > 1u) return N60_STATUS_BAD_ARGUMENT;
    const uint32_t channels = o.layout->channelCount;
    if (channels < 3u || channels > N60_XTC_SURROUND_MAX_CHANNELS) return N60_STATUS_BAD_ARGUMENT;
    const uint32_t inputs = o.input_channel_count == 0u ? channels : o.input_channel_count;
    if (inputs > N60_XTC_SURROUND_MAX_CHANNELS) return N60_STATUS_BAD_ARGUMENT;
    const uint32_t block = o.max_block_frames == 0u ? N60_XTC_SURROUND_DEFAULT_BLOCK : o.max_block_frames;
    if (block > kMaxBlock) return N60_STATUS_BAD_ARGUMENT;

    const n60_binaural_profile &p = *o.profile;
    // Fixed head only: one orientation, no elevation sets, no wrap (head following is V2-28).
    if (p.structSize < sizeof(n60_binaural_profile) || p.orientations != 1u || p.elevations != 0u || p.wrap != 0u ||
        p.responses == nullptr || p.taps == 0u || p.taps > N60_GRAPH_BINAURAL_MAX_TAPS)
        return N60_STATUS_BAD_ARGUMENT;
    if (p.tailTaps > 0u && p.tailResponses == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (p.equalEarChannel < -1 || p.equalEarChannel >= static_cast<int32_t>(channels)) return N60_STATUS_BAD_ARGUMENT;
    if (!finite(p.responses, static_cast<size_t>(channels) * 2u * p.taps)) return N60_STATUS_BAD_ARGUMENT;
    if (p.tailTaps > 0u && !finite(p.tailResponses, static_cast<size_t>(channels) * 2u * p.tailTaps))
        return N60_STATUS_BAD_ARGUMENT;

    uint32_t source[N60_XTC_SURROUND_MAX_CHANNELS] = {};
    bool used[N60_XTC_SURROUND_MAX_CHANNELS] = {};
    for (uint32_t c = 0; c < channels; ++c) {
        const uint32_t s = o.source_channel == nullptr ? c : o.source_channel[c];
        if (s >= inputs || used[s]) return N60_STATUS_BAD_ARGUMENT;
        used[s] = true;
        source[c] = s;
    }

    float gain = 1.0f;
    if (o.peak_safe != 0u) {
        const double worst = worstEarL1(p, channels);
        if (!(worst > 0.0) || !std::isfinite(worst)) return N60_STATUS_BAD_ARGUMENT;
        if (worst > 1.0) gain = static_cast<float>(1.0 / worst);
    }

    n60_layout_options lo{};
    lo.structSize = sizeof(n60_layout_options);
    lo.sampleRate = o.sample_rate;
    lo.maxBlockFrames = block;
    lo.layout = o.layout;
    lo.mode = N60_MODE_BINAURAL;
    lo.inputGain = gain;
    lo.binaural = o.profile;
    // No limiter here: the stereo session's output graph carries the protection (the host marks the fold as needing
    // its limiter), and a limiter before the canceller would sit where it cannot see the speaker feeds.
    lo.protection = 0u;
    n60_layout_graph *layoutGraph = nullptr;
    n60_status status = n60_layout_graph_build(&lo, &layoutGraph);
    if (status != N60_STATUS_OK) return status;
    n60_graph *graph = nullptr;
    status = n60_graph_build(n60_layout_graph_desc(layoutGraph), &graph);
    n60_layout_graph_free(layoutGraph);
    if (status != N60_STATUS_OK) return status;

    auto *r = new (std::nothrow) n60_xtc_surround();
    float *scratch = static_cast<float *>(std::calloc(static_cast<size_t>(channels) * block, sizeof(float)));
    if (r == nullptr || scratch == nullptr) {
        delete r;
        std::free(scratch);
        n60_graph_retire(graph);
        return N60_STATUS_OUT_OF_MEMORY;
    }
    r->graph = graph;
    r->channels = channels;
    r->inputs = inputs;
    r->block = block;
    r->latency = n60_graph_latency_frames(graph);
    r->gain = gain;
    r->scratch = scratch;
    for (uint32_t c = 0; c < channels; ++c) {
        r->source[c] = source[c];
        r->lanes[c] = scratch + static_cast<size_t>(c) * block;
    }
    *out = r;
    return N60_STATUS_OK;
}

void n60_xtc_surround_free(n60_xtc_surround *renderer) {
    if (renderer == nullptr) return;
    n60_graph_retire(renderer->graph);
    std::free(renderer->scratch);
    delete renderer;
}

uint32_t n60_xtc_surround_latency_frames(const n60_xtc_surround *renderer) {
    return renderer == nullptr ? 0u : renderer->latency;
}

float n60_xtc_surround_gain(const n60_xtc_surround *renderer) { return renderer == nullptr ? 0.0f : renderer->gain; }

void n60_xtc_surround_process(n60_xtc_surround *renderer, const float *const *channels, const uint32_t *strides,
                              uint32_t frames, float *out) N60_FOLD_PROCESS_EFFECTS {
    if (out == nullptr || frames == 0u) return;
    bool ok = renderer != nullptr && channels != nullptr && strides != nullptr;
    for (uint32_t i = 0; ok && i < renderer->inputs; ++i) ok = channels[i] != nullptr;
    if (!ok) {
        for (size_t i = 0; i < 2u * static_cast<size_t>(frames); ++i) out[i] = 0.0f;
        return;
    }
    const n60_xtc_surround &r = *renderer;
    uint32_t done = 0;
    while (done < frames) {
        const uint32_t n = frames - done < r.block ? frames - done : r.block;
        for (uint32_t c = 0; c < r.channels; ++c) {
            const float *src = channels[r.source[c]];
            const size_t stride = strides[r.source[c]];
            float *dst = r.lanes[c];
            for (uint32_t k = 0; k < n; ++k) dst[k] = src[(static_cast<size_t>(done) + k) * stride];
        }
        float *dst = out + 2u * static_cast<size_t>(done);
        if (n60_graph_process(r.graph, r.lanes, r.lanes, n) == N60_STATUS_OK) {
            const float *left = r.lanes[0];
            const float *right = r.lanes[1];
            for (uint32_t k = 0; k < n; ++k) {
                dst[2u * k] = left[k];
                dst[2u * k + 1u] = right[k];
            }
        } else {
            for (size_t i = 0; i < 2u * static_cast<size_t>(n); ++i) dst[i] = 0.0f;
        }
        done += n;
    }
}

}  // extern "C"
