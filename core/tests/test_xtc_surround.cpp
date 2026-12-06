// E35 S3 part 5 (G6): behavioural tests for n60/xtc_surround.h, the capture-side virtual-speaker render that feeds the
// crosstalk canceller with a 5.1 or 7.1 programme. Covers the refusals (a moving head, bad channel maps, bad options),
// the render against a direct double-precision convolution at the eight standard rates with an interleaved capture in
// another channel order, irregular callback sizes against the chunk, the equal-ear LFE, the late tail at a rate where
// the tail convolver runs undecimated, the peak-safe gain, the reported latency, determinism, silence on bad arguments,
// and no allocation while processing. Everything is deterministic (seeded xorshift).
#include "n60/n60.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

static long allocations = 0;
static bool counting = false;
void *operator new(std::size_t n) {
    if (counting) ++allocations;
    void *p = std::malloc(n ? n : 1);
    if (p == nullptr) std::abort();
    return p;
}
void *operator new[](std::size_t n) { return operator new(n); }
void *operator new(std::size_t n, const std::nothrow_t &) noexcept {
    if (counting) ++allocations;
    return std::malloc(n ? n : 1);
}
void *operator new[](std::size_t n, const std::nothrow_t &t) noexcept { return operator new(n, t); }
void operator delete(void *p) noexcept {
    if (counting) ++allocations;
    std::free(p);
}
void operator delete[](void *p) noexcept { operator delete(p); }
void operator delete(void *p, std::size_t) noexcept { operator delete(p); }
void operator delete[](void *p, std::size_t) noexcept { operator delete(p); }

static int failures = 0;
#define CHECKF(cond, ...)                                                      \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL %s:%d ", __FILE__, __LINE__);           \
            std::fprintf(stderr, __VA_ARGS__);                                 \
            std::fprintf(stderr, "\n");                                        \
            ++failures;                                                        \
        }                                                                      \
    } while (0)

typedef std::vector<float> Buf;
static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

static uint32_t rngState = 23;
static float noise() {
    rngState ^= rngState << 13;
    rngState ^= rngState >> 17;
    rngState ^= rngState << 5;
    return static_cast<float>(static_cast<double>(rngState) / 4294967296.0 - 0.5);
}

static n60_layout layoutFor(uint32_t id) {
    n60_layout l{};
    n60_layout_standard(id, &l);
    return l;
}

// One fixed-head response set: channels x 2 ears x taps, decaying noise (a stand-in for HRIRs; the render is linear).
struct Profile {
    Buf early, tail;
    n60_binaural_profile p{};
    Profile(uint32_t channels, uint32_t taps, uint32_t tailTaps, int32_t equalEar, uint32_t declared, float scale) {
        early.resize(size_t(channels) * 2 * taps);
        for (size_t i = 0; i < early.size(); ++i) {
            const size_t t = i % taps;
            early[i] = scale * noise() * static_cast<float>(std::exp(-3.0 * double(t) / taps));
        }
        tail.resize(size_t(channels) * 2 * tailTaps);
        for (float &v : tail) v = 0.05f * scale * noise();
        p.structSize = sizeof p;
        p.taps = taps;
        p.orientations = 1;
        p.equalEarChannel = equalEar;
        p.declaredLatency = declared;
        p.responses = early.data();
        p.tailTaps = tailTaps;
        p.tailResponses = tailTaps > 0 ? tail.data() : nullptr;
    }
    // The full response of channel c at ear e (early then tail), with the equal-ear average applied.
    std::vector<double> full(uint32_t c, uint32_t e) const {
        const uint32_t T = p.taps, L = p.tailTaps;
        std::vector<double> h(T + L);
        for (uint32_t ear = 0; ear < 2; ++ear) {
            if (p.equalEarChannel != int32_t(c) && ear != e) continue;
            const double w = p.equalEarChannel == int32_t(c) ? 0.5 : 1.0;
            for (uint32_t t = 0; t < T; ++t) h[t] += w * early[(size_t(c) * 2 + ear) * T + t];
            for (uint32_t t = 0; t < L; ++t) h[T + t] += w * tail[(size_t(c) * 2 + ear) * L + t];
        }
        return h;
    }
};

static n60_xtc_surround_options optionsFor(double rate, const n60_layout *layout, const Profile &prof,
                                           const uint32_t *map, uint32_t inputs, uint32_t block, uint32_t peakSafe) {
    n60_xtc_surround_options o{};
    o.struct_size = sizeof o;
    o.sample_rate = rate;
    o.max_block_frames = block;
    o.layout = layout;
    o.profile = &prof.p;
    o.source_channel = map;
    o.input_channel_count = inputs;
    o.peak_safe = peakSafe;
    return o;
}

// Renders an interleaved capture of `inputs` channels in callback sizes that cycle through `sizes`.
static Buf render(n60_xtc_surround *r, const Buf &capture, uint32_t inputs, uint32_t frames,
                  const std::vector<uint32_t> &sizes, bool countAllocations = false) {
    Buf out(2 * size_t(frames));
    const float *ch[N60_XTC_SURROUND_MAX_CHANNELS];
    uint32_t strides[N60_XTC_SURROUND_MAX_CHANNELS];
    uint32_t done = 0;
    size_t k = 0;
    while (done < frames) {
        const uint32_t n = std::min(sizes[k++ % sizes.size()], frames - done);
        for (uint32_t i = 0; i < inputs; ++i) {
            ch[i] = capture.data() + size_t(done) * inputs + i;
            strides[i] = inputs;
        }
        counting = countAllocations;
        n60_xtc_surround_process(r, ch, strides, n, out.data() + 2 * size_t(done));
        counting = false;
        done += n;
    }
    return out;
}

// The direct render: ear e = gain * sum over layout channels c of full(c, e) * input map[c], delayed by `latency`.
static double maxError(const Profile &prof, uint32_t channels, const uint32_t *map, uint32_t inputs, const Buf &capture,
                       uint32_t frames, uint32_t latency, double gain, const Buf &out, double *peakOut) {
    double err = 0, peak = 0;
    for (uint32_t e = 0; e < 2; ++e) {
        std::vector<double> y(frames, 0.0);
        for (uint32_t c = 0; c < channels; ++c) {
            const std::vector<double> h = prof.full(c, e);
            const uint32_t src = map ? map[c] : c;
            for (uint32_t n = latency; n < frames; ++n) {
                double acc = 0;
                const uint32_t m = n - latency;
                const uint32_t top = std::min<uint32_t>(uint32_t(h.size()) - 1, m);
                for (uint32_t t = 0; t <= top; ++t) acc += h[t] * capture[size_t(m - t) * inputs + src];
                y[n] += acc;
            }
        }
        for (uint32_t n = 0; n < frames; ++n) {
            const double want = gain * y[n];
            err = std::max(err, std::fabs(want - double(out[2 * size_t(n) + e])));
            peak = std::max(peak, std::fabs(want));
        }
    }
    if (peakOut) *peakOut = peak;
    return err;
}

static Buf captureNoise(uint32_t inputs, uint32_t frames, float level) {
    Buf b(size_t(inputs) * frames);
    for (float &v : b) v = level * noise();
    return b;
}

static void refusals() {
    n60_layout l51 = layoutFor(N60_LAYOUT_5_1);
    Profile prof(6, 64, 0, -1, 0, 0.1f);
    n60_xtc_surround *r = reinterpret_cast<n60_xtc_surround *>(1);
    n60_xtc_surround_options o = optionsFor(48000, &l51, prof, nullptr, 0, 0, 0);
    CHECKF(n60_xtc_surround_create(&o, nullptr) == N60_STATUS_BAD_ARGUMENT, "null out");
    CHECKF(n60_xtc_surround_create(nullptr, &r) == N60_STATUS_BAD_ARGUMENT && r == nullptr, "null options clears out");
    auto refused = [&](n60_xtc_surround_options bad, const char *what) {
        n60_xtc_surround *x = nullptr;
        const n60_status s = n60_xtc_surround_create(&bad, &x);
        CHECKF(s != N60_STATUS_OK && x == nullptr, "%s refused (status %d)", what, int(s));
        n60_xtc_surround_free(x);
    };
    n60_xtc_surround_options b = o;
    b.struct_size = 8;
    refused(b, "short struct");
    b = o;
    b.reserved = 1;
    refused(b, "reserved");
    b = o;
    b.sample_rate = 400000;
    refused(b, "rate above 384 kHz");
    b = o;
    b.sample_rate = NAN;
    refused(b, "NaN rate");
    b = o;
    b.peak_safe = 2;
    refused(b, "peak_safe 2");
    b = o;
    b.max_block_frames = 20000;
    refused(b, "block above 16384");
    n60_layout stereo = layoutFor(N60_LAYOUT_STEREO);
    b = o;
    b.layout = &stereo;
    refused(b, "stereo programme");
    n60_layout wide{};
    wide.structSize = sizeof wide;
    wide.channelCount = 17;
    for (uint32_t c = 0; c < 17; ++c) wide.roles[c] = N60_ROLE_CUSTOM_1 + c;
    b = o;
    b.layout = &wide;
    refused(b, "17 programme channels");
    b = o;
    b.layout = nullptr;
    refused(b, "null layout");
    b = o;
    b.profile = nullptr;
    refused(b, "null profile");
    {
        Profile moving(6, 64, 0, -1, 0, 0.1f);
        moving.p.orientations = 2;
        refused(optionsFor(48000, &l51, moving, nullptr, 0, 0, 0), "two orientations (a moving head)");
        moving.p.orientations = 1;
        moving.p.elevations = 1;
        refused(optionsFor(48000, &l51, moving, nullptr, 0, 0, 0), "elevation sets");
        moving.p.elevations = 0;
        moving.p.wrap = 1;
        refused(optionsFor(48000, &l51, moving, nullptr, 0, 0, 0), "wrap");
        moving.p.wrap = 0;
        moving.p.tailTaps = 10;
        moving.p.tailResponses = nullptr;
        refused(optionsFor(48000, &l51, moving, nullptr, 0, 0, 0), "tail without responses");
        moving.p.tailTaps = 0;
        moving.p.equalEarChannel = 6;
        refused(optionsFor(48000, &l51, moving, nullptr, 0, 0, 0), "equal-ear channel out of range");
        moving.p.equalEarChannel = -1;
        moving.early[5] = NAN;
        refused(optionsFor(48000, &l51, moving, nullptr, 0, 0, 0), "non-finite response");
    }
    const uint32_t dup[6] = {0, 1, 2, 3, 4, 4};
    refused(optionsFor(48000, &l51, prof, dup, 6, 0, 0), "a capture channel used twice");
    const uint32_t far[6] = {0, 1, 2, 3, 4, 8};
    refused(optionsFor(48000, &l51, prof, far, 8, 0, 0), "nothing reads past the map, but 8 is past 8 inputs");
    refused(optionsFor(48000, &l51, prof, nullptr, 4, 0, 0), "fewer inputs than channels without a map");
    refused(optionsFor(48000, &l51, prof, nullptr, 17, 0, 0), "17 inputs");
    Profile silent(6, 64, 0, -1, 0, 0.0f);
    refused(optionsFor(48000, &l51, silent, nullptr, 0, 0, 1), "peak-safe over all-zero responses");
}

// The render against the direct convolution at the eight rates: a 7.1 programme captured as 10 interleaved channels
// in another order, irregular callback sizes against a 256-frame chunk, LFE equal-ear, a declared latency.
static void rendersAtEveryRate() {
    n60_layout l71 = layoutFor(N60_LAYOUT_7_1);
    const uint32_t channels = l71.channelCount;
    CHECKF(channels == 8, "7.1 has 8 channels");
    const uint32_t map[8] = {9, 0, 4, 2, 7, 1, 5, 3};
    const uint32_t inputs = 10;
    int lfe = -1;
    for (uint32_t c = 0; c < channels; ++c) {
        if (l71.roles[c] == N60_ROLE_LFE) lfe = int(c);
    }
    CHECKF(lfe >= 0, "7.1 has an LFE");
    for (double rate : kRates) {
        const uint32_t taps = uint32_t(std::lround(rate * 0.004));  // 4 ms early part, no tail (exact at every rate)
        Profile prof(channels, taps, 0, lfe, 7, 0.05f);
        n60_xtc_surround_options o = optionsFor(rate, &l71, prof, map, inputs, 256, 0);
        n60_xtc_surround *r = nullptr;
        CHECKF(n60_xtc_surround_create(&o, &r) == N60_STATUS_OK && r != nullptr, "create at %.0f", rate);
        if (r == nullptr) continue;
        const uint32_t latency = n60_xtc_surround_latency_frames(r);
        CHECKF(latency == N60_GRAPH_BINAURAL_PARTITION_FRAMES + 7, "latency %u at %.0f", latency, rate);
        CHECKF(n60_xtc_surround_gain(r) == 1.0f, "unity gain without peak-safe");
        const uint32_t frames = taps + latency + 1500;
        const Buf capture = captureNoise(inputs, frames, 0.5f);
        const Buf out = render(r, capture, inputs, frames, {37, 512, 1, 300, 129});
        double peak = 0;
        // The declared latency is the responses' own onset: reported, never applied (the stage delays by its partition).
        const double err = maxError(prof, channels, map, inputs, capture, frames, N60_GRAPH_BINAURAL_PARTITION_FRAMES,
                                    1.0, out, &peak);
        CHECKF(peak > 0.01 && err < 2e-5 * std::max(1.0, peak), "render at %.0f: error %.3g (peak %.3g)", rate, err, peak);
        n60_xtc_surround_free(r);
    }
}

// The late tail at 48 kHz (the tail convolver runs undecimated at or below N60_GRAPH_BINAURAL_TAIL_MAX_RATE, so the
// whole response is exact there); 5.1 in its own order.
static void rendersTheTail() {
    n60_layout l51 = layoutFor(N60_LAYOUT_5_1);
    const double rate = 48000;
    Profile prof(6, 960, 2400, -1, 0, 0.05f);
    n60_xtc_surround_options o = optionsFor(rate, &l51, prof, nullptr, 0, 0, 0);
    n60_xtc_surround *r = nullptr;
    CHECKF(n60_xtc_surround_create(&o, &r) == N60_STATUS_OK, "create with a tail");
    if (r == nullptr) return;
    const uint32_t latency = n60_xtc_surround_latency_frames(r);
    const uint32_t frames = latency + 960 + 2400 + 800;
    const Buf capture = captureNoise(6, frames, 0.5f);
    const Buf out = render(r, capture, 6, frames, {512});
    double peak = 0;
    const double err = maxError(prof, 6, nullptr, 6, capture, frames, latency, 1.0, out, &peak);
    CHECKF(err < 2e-5 * std::max(1.0, peak), "tail render: error %.3g (peak %.3g)", err, peak);
    n60_xtc_surround_free(r);
}

// Peak-safe: the gain is 1 / the larger ear's sum of |response| and the output is the unscaled render times it.
static void peakSafe() {
    n60_layout l51 = layoutFor(N60_LAYOUT_5_1);
    Profile prof(6, 200, 0, 3, 0, 0.5f);  // loud responses: the L1 sum is far above 1
    double ear[2] = {0, 0};
    for (uint32_t c = 0; c < 6; ++c) {
        double own[2] = {0, 0};
        for (uint32_t e = 0; e < 2; ++e) {
            for (uint32_t t = 0; t < 200; ++t) own[e] += std::fabs(double(prof.early[(size_t(c) * 2 + e) * 200 + t]));
        }
        if (c == 3) own[0] = own[1] = std::max(own[0], own[1]);
        ear[0] += own[0];
        ear[1] += own[1];
    }
    const double want = 1.0 / std::max(ear[0], ear[1]);
    n60_xtc_surround_options o = optionsFor(96000, &l51, prof, nullptr, 0, 0, 1);
    n60_xtc_surround *r = nullptr;
    CHECKF(n60_xtc_surround_create(&o, &r) == N60_STATUS_OK, "create peak-safe");
    if (r == nullptr) return;
    CHECKF(std::fabs(n60_xtc_surround_gain(r) - want) < 1e-6 * want, "peak-safe gain %.6g, want %.6g",
           n60_xtc_surround_gain(r), want);
    // Full-scale noise cannot exceed full scale at either ear.
    const uint32_t latency = n60_xtc_surround_latency_frames(r);
    const uint32_t frames = latency + 1200;
    const Buf capture = captureNoise(6, frames, 1.0f);
    const Buf out = render(r, capture, 6, frames, {256});
    const double err = maxError(prof, 6, nullptr, 6, capture, frames, latency, want, out, nullptr);
    CHECKF(err < 1e-5, "peak-safe render error %.3g", err);
    float peak = 0;
    for (float v : out) peak = std::max(peak, std::fabs(v));
    CHECKF(peak <= 1.0f, "peak-safe output peak %.4f", peak);
    n60_xtc_surround_free(r);
}

// Two renderers on the same input agree bit for bit; process allocates nothing; bad arguments write silence.
static void determinismAllocationAndSilence() {
    n60_layout l51 = layoutFor(N60_LAYOUT_5_1);
    Profile prof(6, 1536, 0, 3, 0, 0.05f);
    n60_xtc_surround_options o = optionsFor(384000, &l51, prof, nullptr, 0, 0, 0);
    n60_xtc_surround *a = nullptr, *b = nullptr;
    CHECKF(n60_xtc_surround_create(&o, &a) == N60_STATUS_OK && n60_xtc_surround_create(&o, &b) == N60_STATUS_OK,
           "create twice");
    if (a == nullptr || b == nullptr) return;
    const uint32_t frames = 6000;
    const Buf capture = captureNoise(6, frames, 0.5f);
    allocations = 0;
    const Buf x = render(a, capture, 6, frames, {16, 512, 3000}, true);
    CHECKF(allocations == 0, "process allocated %ld times", allocations);
    const Buf y = render(b, capture, 6, frames, {16, 512, 3000});
    CHECKF(std::memcmp(x.data(), y.data(), x.size() * sizeof(float)) == 0, "deterministic");
    Buf out(64, 1.0f);
    n60_xtc_surround_process(nullptr, nullptr, nullptr, 32, out.data());
    bool silent = true;
    for (float v : out) silent = silent && v == 0.0f;
    CHECKF(silent, "a null renderer writes silence");
    out.assign(64, 1.0f);
    const float *ch[6] = {capture.data(), nullptr, nullptr, nullptr, nullptr, nullptr};
    const uint32_t strides[6] = {6, 6, 6, 6, 6, 6};
    n60_xtc_surround_process(a, ch, strides, 32, out.data());
    silent = true;
    for (float v : out) silent = silent && v == 0.0f;
    CHECKF(silent, "a missing channel pointer writes silence");
    CHECKF(n60_xtc_surround_latency_frames(nullptr) == 0 && n60_xtc_surround_gain(nullptr) == 0.0f, "null queries");
    n60_xtc_surround_free(a);
    n60_xtc_surround_free(b);
    n60_xtc_surround_free(nullptr);
    CHECKF(n60_xtc_surround_abi_version() == N60_XTC_SURROUND_ABI_VERSION, "abi version");
}

int main() {
    refusals();
    rendersAtEveryRate();
    rendersTheTail();
    peakSafe();
    determinismAllocationAndSilence();
    if (failures == 0) std::printf("xtc surround ok\n");
    return failures == 0 ? 0 : 1;
}
