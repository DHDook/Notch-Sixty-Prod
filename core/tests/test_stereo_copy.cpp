// E20 S11 part 2 (G48, G51): the bridge copy kernels (n60/stereo_copy.h) against plain scalar loops, and the core route
// meter (n60/speaker_output_map.h) block form against the per-frame form. Copies are checked bit for bit (memcmp) with
// NaN, Inf, denormal and negative-zero patterns, every length 0 to 70, offset starts that break alignment, and the stride
// cases the bridges meet (pair-interleaved, planar, wide strides). The meter is checked for identical peak, square sum and
// over-range counts, including a NaN burst.
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/speaker_output_map.h"
#include "n60/stereo_copy.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

namespace {

float pattern(uint32_t i) {
    static const uint32_t bits[] = {0x7fc00000u, 0x7f800000u, 0xff800000u, 0x00000001u, 0x80000000u, 0x3f800000u, 0xbf19999au};
    uint32_t b = bits[i % 7u] ^ (i * 2654435761u & 0x00ff0000u & (i % 7u == 5u ? 0xffffffffu : 0u));
    if (i % 3u == 0u) { float f = float(int(i % 97u) - 48) * 0.0137f; return f; }
    float f; std::memcpy(&f, &b, 4); return f;
}

bool same(const float *a, const float *b, size_t n) { return std::memcmp(a, b, n * sizeof(float)) == 0; }

void testCopies() {
    for (uint32_t frames = 0; frames <= 70; ++frames) {
        for (uint32_t off = 0; off < 3; ++off) {
            std::vector<float> src(2u * (frames + 4u));
            for (size_t i = 0; i < src.size(); ++i) src[i] = pattern(uint32_t(i));
            const float *in = src.data() + off;
            std::vector<float> l(frames + 4u, 9.0f), r(frames + 4u, 9.0f), rl(frames + 4u, 9.0f), rr(frames + 4u, 9.0f);
            n60_deinterleave_stereo(in, frames, l.data() + off, r.data() + off);
            for (uint32_t i = 0; i < frames; ++i) { rl[off + i] = in[2u * i]; rr[off + i] = in[2u * i + 1u]; }
            CHECK(same(l.data(), rl.data(), l.size()) && same(r.data(), rr.data(), r.size()), "deinterleave n=%u off=%u", frames, off);

            std::vector<float> back(src.size(), 7.0f), ref(src.size(), 7.0f);
            n60_interleave_stereo(l.data() + off, r.data() + off, frames, back.data() + off);
            for (uint32_t i = 0; i < frames; ++i) { ref[off + 2u * i] = rl[off + i]; ref[off + 2u * i + 1u] = rr[off + i]; }
            CHECK(same(back.data(), ref.data(), back.size()), "interleave n=%u off=%u", frames, off);

            // Gather: pair-interleaved (memcpy path), planar (unit strides), and a wide-stride six-channel view.
            std::vector<float> g(2u * frames + 2u, 5.0f), gr(2u * frames + 2u, 5.0f);
            n60_gather_stereo_frames(in, 2u, in + 1, 2u, frames, g.data());
            for (uint32_t i = 0; i < frames; ++i) { gr[2u * i] = in[2u * i]; gr[2u * i + 1u] = in[2u * i + 1u]; }
            CHECK(same(g.data(), gr.data(), g.size()), "gather pairs n=%u", frames);
            std::fill(g.begin(), g.end(), 5.0f); std::fill(gr.begin(), gr.end(), 5.0f);
            n60_gather_stereo_frames(l.data() + off, 1u, r.data() + off, 1u, frames, g.data());
            for (uint32_t i = 0; i < frames; ++i) { gr[2u * i] = l[off + i]; gr[2u * i + 1u] = r[off + i]; }
            CHECK(same(g.data(), gr.data(), g.size()), "gather planar n=%u", frames);
            std::vector<float> wide(6u * (frames + 1u));
            for (size_t i = 0; i < wide.size(); ++i) wide[i] = pattern(uint32_t(i) + 11u);
            std::fill(g.begin(), g.end(), 5.0f); std::fill(gr.begin(), gr.end(), 5.0f);
            n60_gather_stereo_frames(wide.data() + 2, 6u, wide.data() + 5, 6u, frames, g.data());
            for (uint32_t i = 0; i < frames; ++i) { gr[2u * i] = wide[2u + 6u * i]; gr[2u * i + 1u] = wide[5u + 6u * i]; }
            CHECK(same(g.data(), gr.data(), g.size()), "gather wide n=%u", frames);

            // Scatter: into a pair-interleaved buffer, a planar one and the six-channel view.
            std::vector<float> o(2u * frames + 2u, 3.0f), orf(2u * frames + 2u, 3.0f);
            n60_scatter_stereo_planar(l.data() + off, r.data() + off, frames, o.data(), 2u, o.data() + 1, 2u);
            for (uint32_t i = 0; i < frames; ++i) { orf[2u * i] = l[off + i]; orf[2u * i + 1u] = r[off + i]; }
            CHECK(same(o.data(), orf.data(), o.size()), "scatter pairs n=%u", frames);
            std::vector<float> po(frames + 1u, 3.0f), pr(frames + 1u, 3.0f), pro(frames + 1u, 3.0f), prr(frames + 1u, 3.0f);
            n60_scatter_stereo_planar(l.data() + off, r.data() + off, frames, po.data(), 1u, pr.data(), 1u);
            for (uint32_t i = 0; i < frames; ++i) { pro[i] = l[off + i]; prr[i] = r[off + i]; }
            CHECK(same(po.data(), pro.data(), po.size()) && same(pr.data(), prr.data(), pr.size()), "scatter planar n=%u", frames);
            std::vector<float> w2(6u * (frames + 1u), 2.0f), w2r(6u * (frames + 1u), 2.0f);
            n60_scatter_stereo_planar(l.data() + off, r.data() + off, frames, w2.data() + 1, 6u, w2.data() + 4, 6u);
            for (uint32_t i = 0; i < frames; ++i) { w2r[1u + 6u * i] = l[off + i]; w2r[4u + 6u * i] = r[off + i]; }
            CHECK(same(w2.data(), w2r.data(), w2.size()), "scatter wide n=%u", frames);
        }
    }
    // N channels to planes, 1 to 16 channels, plane stride wider than the block.
    for (uint32_t ch = 1; ch <= 16; ++ch) {
        for (uint32_t frames : {0u, 1u, 5u, 64u, 129u}) {
            const size_t stride = size_t(frames) + 7u;
            std::vector<float> src(size_t(ch) * frames + 1u);
            for (size_t i = 0; i < src.size(); ++i) src[i] = pattern(uint32_t(i) + 3u);
            std::vector<float> planes(size_t(ch) * stride, 4.0f), ref(size_t(ch) * stride, 4.0f);
            n60_deinterleave_channels(src.data(), ch, frames, planes.data(), stride);
            for (uint32_t c = 0; c < ch; ++c) for (uint32_t i = 0; i < frames; ++i) ref[c * stride + i] = src[size_t(i) * ch + c];
            CHECK(same(planes.data(), ref.data(), planes.size()), "channels ch=%u n=%u", ch, frames);
        }
    }
}

void testRouteMeter() {
    N60SpeakerOutputRouteDescriptor routes[] = {
        {N60SpeakerOutputBusLeftFullRange, 0}, {N60SpeakerOutputBusRightFullRange, 1}, {N60SpeakerOutputBusLeftLow, 2},
        {N60SpeakerOutputBusSubMono, 3}};
    N60SameDeviceOutputMap map;
    CHECK(N60SameDeviceOutputMapCompile(4, routes, 4, &map), "compile");
    for (uint32_t frames : {0u, 1u, 3u, 128u, 300u}) {
        std::vector<std::vector<float>> bus(N60SpeakerOutputBusCount, std::vector<float>(frames + 1u));
        for (uint32_t b = 0; b < N60SpeakerOutputBusCount; ++b)
            for (uint32_t i = 0; i < frames; ++i) {
                float v = float(int((i * 31u + b * 7u) % 211u) - 105) * 0.011f;   // some above full scale
                if ((i + b) % 17u == 5u) v = pattern(i * 7u + b);                 // NaN, Inf, denormal, negative zero
                bus[b][i] = v;
            }
        const float *planes[N60SpeakerOutputBusCount];
        for (uint32_t b = 0; b < N60SpeakerOutputBusCount; ++b) planes[b] = bus[b].data();
        N60RouteMeterAccumulator block = {}, frameWise = {};
        N60RouteMeterAccumulateBlock(&block, &map, planes, frames);
        for (uint32_t i = 0; i < frames; ++i) {
            N60SpeakerBusFrame f = N60SpeakerBusFrameMakeSilence();
            for (uint32_t b = 0; b < N60SpeakerOutputBusCount; ++b) f.values[b] = bus[b][i];  // direct: Set refuses non-finite values
            N60RouteMeterAccumulate(&frameWise, &map, &f);
        }
        CHECK(std::memcmp(&block, &frameWise, sizeof block) == 0, "route meter block vs frame n=%u", frames);
        if (frames == 300u) CHECK(block.overRange[0] > 0u && block.peak[0] > 1.0f, "over-range exercised");
    }
    N60SameDeviceOutputMap invalid = {};
    N60RouteMeterAccumulator acc = {};
    const float zeros[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    const float *zp[N60SpeakerOutputBusCount];
    for (uint32_t b = 0; b < N60SpeakerOutputBusCount; ++b) zp[b] = zeros;
    N60RouteMeterAccumulateBlock(&acc, &invalid, zp, 4);
    CHECK(acc.peak[0] == 0.0f && acc.squareSum[0] == 0.0, "an invalid map leaves the accumulator alone");
}

}  // namespace

int main() {
    testCopies();
    testRouteMeter();
    if (failures == 0) std::printf("stereo copy and route meter checks passed\n");
    return failures == 0 ? 0 : 1;
}
