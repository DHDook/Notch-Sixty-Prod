// E6 S12e: the PEQ stage's kernel types (ABI v26) at the eight standard rates. Constant-Q peaking (type 8) and the
// Linkwitz transform as a numerator/denominator pair (types 9 and 10) match the kernel's biquads, a chain of three PEQ
// stages (more than 16 sections) matches the sections run one after another, and the pairing rules refuse stray halves.
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "n60/biquad.h"
#include "n60/graph.h"

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f\n", what, rate); ++failures; }
}

n60_stage_desc stage(uint32_t id, const float *p, uint32_t count) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_PEQ;
    s.stageId = id;
    s.laneA = 0;
    s.params = p;
    s.paramCount = count;
    return s;
}

n60_status build(double rate, n60_stage_desc *st, uint32_t n, n60_graph **g) {
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = 1;
    d.stages = st;
    d.stageCount = n;
    return n60_graph_build(&d, g);
}

std::vector<float> run(n60_graph *g, const std::vector<float> &in) {
    std::vector<float> out(in.size());
    for (size_t off = 0; off < in.size(); off += 512) {
        const uint32_t n = (uint32_t)std::fmin(512.0, (double)(in.size() - off));
        const float *ip[1] = {in.data() + off};
        float *op[1] = {out.data() + off};
        n60_graph_process(g, ip, op, n);
    }
    return out;
}

struct Bq { double b0, b1, b2, a1, a2, z1 = 0, z2 = 0; };
double step(Bq &c, double x) {
    const double y = c.b0 * x + c.z1;
    c.z1 = c.b1 * x - c.a1 * y + c.z2;
    c.z2 = c.b2 * x - c.a2 * y;
    return y;
}

// Cookbook peaking with the given (Q already adjusted) at double precision.
Bq peaking(double rate, double f, double gainDb, double q) {
    const double A = std::pow(10.0, gainDb / 40.0), w = 2.0 * M_PI * f / rate, alpha = std::sin(w) / (2.0 * q), cw = std::cos(w);
    const double a0 = 1 + alpha / A;
    return {(1 + alpha * A) / a0, -2 * cw / a0, (1 - alpha * A) / a0, -2 * cw / a0, (1 - alpha / A) / a0};
}

std::vector<float> noise(size_t n) {
    std::vector<float> v(n);
    uint32_t s = 12345u;
    for (auto &x : v) { s = s * 1664525u + 1013904223u; x = 0.4f * ((float)((s >> 8) & 0xFFFF) / 65536.0f - 0.5f); }
    return v;
}

double maxDiff(const std::vector<float> &a, const std::vector<double> &b) {
    double m = 0;
    for (size_t i = 0; i < a.size(); ++i) m = std::fmax(m, std::fabs((double)a[i] - b[i]));
    return m;
}
// E33 G124: the eight parameters of a Linkwitz transform in deviation form, as the app sends them.
void linkwitz(double rate, double f0, double q0, double fp, double qp, float out[8]) {
    double d[5];
    check(N60BiquadDesignLinkwitzTransformDeviation(rate, f0, q0, fp, qp, d), "linkwitz design", rate);
    const float p[8] = {9, (float)d[0], (float)d[1], (float)d[2], 10, (float)d[3], (float)d[4], 1};
    std::memcpy(out, p, sizeof p);
}

// A live edit of a low-Q0 transform (its n2 is negative, outside a Q range) is accepted and ends as a fresh graph does.
void testPreparedLiveEdit(double rate) {
    float before[8], after[8];
    linkwitz(rate, 2000, 0.1, 40, 0.707, before);
    linkwitz(rate, 2500, 0.1, 50, 0.707, after);
    n60_stage_desc st[1] = {stage(1, before, 8)};
    n60_stage_desc want[1] = {stage(1, after, 8)};
    n60_graph *g = nullptr, *reference = nullptr;
    if (build(rate, st, 1, &g) != N60_STATUS_OK || build(rate, want, 1, &reference) != N60_STATUS_OK) {
        check(false, "build live edit", rate);
        return;
    }
    n60_param_record records[5];
    const uint32_t indices[5] = {1, 2, 3, 5, 6};
    for (int i = 0; i < 5; ++i) records[i] = {1, indices[i], after[indices[i]], 0};
    const n60_status posted = n60_graph_post_params(g, records, 5);
    check(posted == N60_STATUS_OK, "low-Q0 live edit accepted", rate);
    const std::vector<float> silence(1u << 17, 0.0f);
    run(g, silence);
    run(reference, silence);
    const auto in = noise(4096);
    const auto expect = run(reference, in);
    const auto got = run(g, in);
    check(maxDiff(got, std::vector<double>(expect.begin(), expect.end())) < 1e-4, "live edit matches a fresh graph", rate);
    // An unstable denominator never reaches the audio: neither half changes.
    const n60_param_record hostile[2] = {{1, 1, after[1] * 4, 0}, {1, 5, -1.0f, 0}};
    check(n60_graph_post_params(g, hostile, 2) == N60_STATUS_OK, "finite coefficients posted", rate);
    run(g, silence);
    run(reference, silence);
    const auto kept = run(g, in);
    const auto still = run(reference, in);
    check(maxDiff(kept, std::vector<double>(still.begin(), still.end())) < 1e-4, "unstable edit keeps the old design", rate);
    // Changing what the section is needs a publish.
    const n60_param_record retype = {1, 0, 0, 0};
    check(n60_graph_post_params(g, &retype, 1) == N60_STATUS_UNSUPPORTED, "a prepared type is not live", rate);
    n60_graph_retire(g);
    n60_graph_retire(reference);
}

// The DC gain peak (relative to the input) while a transform goes from 80 to 20 Hz, either in one edit or with an
// earlier numerator-only edit still fading when it lands.
double editPeak(double rate, bool earlier) {
    float first[8], second[8], third[8];
    linkwitz(rate, 80, 0.7, 40, 0.7, first);
    linkwitz(rate, 100, 0.7, 40, 0.7, second);  // the numerator only changes
    linkwitz(rate, 20, 0.7, 10, 0.7, third);
    n60_stage_desc st[1] = {stage(1, first, 8)};
    n60_graph *g = nullptr;
    if (build(rate, st, 1, &g) != N60_STATUS_OK) {
        check(false, "build fade", rate);
        return 0;
    }
    const std::vector<float> dc((size_t)rate, 0.01f);
    run(g, dc);
    n60_param_record records[5];
    const uint32_t indices[5] = {1, 2, 3, 5, 6};
    for (int i = 0; i < 3; ++i) records[i] = {1, indices[i], second[indices[i]], 0};
    if (earlier) check(n60_graph_post_params(g, records, 3) == N60_STATUS_OK, "numerator edit", rate);
    double peak = 0;
    for (float v : run(g, std::vector<float>(64, 0.01f))) peak = std::fmax(peak, std::fabs((double)v));
    for (int i = 0; i < 5; ++i) records[i] = {1, indices[i], third[indices[i]], 0};
    check(n60_graph_post_params(g, records, 5) == N60_STATUS_OK, "both halves edit", rate);
    for (float v : run(g, dc)) peak = std::fmax(peak, std::fabs((double)v));
    n60_graph_retire(g);
    return peak / 0.01;
}

// The second edit must not start one half alone: new poles with the old zeros would be a bump near 40 dB. (A live
// change of poles has a transient of its own, so the bound is against the same change made in one edit.)
void testPreparedEditDuringFade(double rate) {
    check(editPeak(rate, true) < 2.0 * editPeak(rate, false), "no half-changed pair", rate);
}

// The mailbox takes 256 records a block, but never cuts a PEQ stage's run there, so the halves of a pair arrive together.
void testPreparedBatchIsNotCut(double rate) {
    float p[8];
    linkwitz(rate, 40, 0.7, 20, 0.7, p);
    const float other[4] = {0, 1000, 0, 0.7f};
    n60_stage_desc st[2] = {stage(1, p, 8), stage(2, other, 4)};
    n60_graph *g = nullptr;
    if (build(rate, st, 2, &g) != N60_STATUS_OK) {
        check(false, "build batch", rate);
        return;
    }
    std::vector<n60_param_record> records(254, {2, 2, 0.0f, 0});
    records.push_back({2, 2, 0.0f, 0});
    for (uint32_t i : {1u, 2u, 3u, 5u, 6u}) records.push_back({1, i, p[i], 0});
    check(n60_graph_post_params(g, records.data(), (uint32_t)records.size()) == N60_STATUS_OK, "large batch", rate);
    run(g, std::vector<float>(64, 0.0f));
    n60_graph_stats stats{};
    n60_graph_get_stats(g, &stats);
    check(stats.paramsApplied == records.size(), "the pair arrives in one block", rate);
    n60_graph_retire(g);
}

// The idle tail is never shorter than the ring of the prepared biquad. It is bounded like every section (twice the
// time for the slowest pole to fall 144 dB), so it is a few times the ring of the real transform, never minutes more.
void testPreparedIdleTail(double rate) {
    const double cases[][4] = {{40, 0.7, 20, 0.707}, {2000, 0.1, 40, 0.707}, {40, 0.7, 5, 8}, {80, 0.7, 20, 0.5}, {80, 0.7, 20, 0.1}};
    for (const auto &c : cases) {
        float p[8];
        linkwitz(rate, c[0], c[1], c[2], c[3], p);
        n60_stage_desc st[1] = {stage(1, p, 8)};
        n60_graph *g = nullptr;
        if (build(rate, st, 1, &g) != N60_STATUS_OK) {
            check(false, "build tail", rate);
            continue;
        }
        // The status is what the last block saw.
        n60_graph_set_idle_policy(g, 1);
        run(g, std::vector<float>(512, 0.0f));
        n60_idle_status status{};
        status.structSize = sizeof status;
        check(n60_graph_get_idle_status(g, &status) == N60_STATUS_OK, "idle status", rate);
        // The last frame of the impulse response above 2^-24, run in double from the same slots.
        const double d0 = p[5], d1 = p[6];
        Bq q = {(double)p[1] + p[2] + p[3], -(double)p[2] - 2.0 * p[3], p[3], d1 + 2.0 * d0 - 2.0, 1.0 - d0 - d1};
        uint64_t last = 0;
        for (uint64_t n = 0; n < (uint64_t)(60 * rate); ++n) {
            if (std::fabs(step(q, n == 0 ? 1.0 : 0.0)) > std::ldexp(1.0, -24)) last = n;
        }
        check(status.tailFrames >= last, "tail covers the ring", rate);
        check(status.tailFrames <= 8 * last + 16384, "tail is near the ring", rate);
        n60_graph_retire(g);
    }
}

// E33 G125: a live change of a prepared pair must not overshoot either steady state. The transforms: f0, Q0, fp, Qp.
struct Lt { double f0, q0, fp, qp; };

// The steady magnitude of the transform at `hz` (0 = DC), from the double biquad.
double magnitude(double rate, const Lt &t, double hz) {
    N60BiquadCoefficients c;
    check(N60BiquadDesignLinkwitzTransform(rate, t.f0, t.q0, t.fp, t.qp, &c), "magnitude design", rate);
    double d[5];
    check(N60BiquadDesignLinkwitzTransformDeviation(rate, t.f0, t.q0, t.fp, t.qp, d), "magnitude deviation", rate);
    // With y = 1 - 1/z the response is (n0 + n1 y + n2 y^2) / (d0 + d1 y + (1 - d0 - d1) y^2).
    const double w = 2.0 * M_PI * hz / rate;
    const double yr = 1.0 - std::cos(w), yi = std::sin(w);
    const double y2r = yr * yr - yi * yi, y2i = 2.0 * yr * yi;
    const double d2 = 1.0 - d[3] - d[4];
    const double nr = d[0] + d[1] * yr + d[2] * y2r, ni = d[1] * yi + d[2] * y2i;
    const double dr = d[3] + d[4] * yr + d2 * y2r, di = d[4] * yi + d2 * y2i;
    return std::hypot(nr, ni) / std::hypot(dr, di);
}

void post(n60_graph *g, const float p[8], double rate) {
    n60_param_record records[5];
    const uint32_t indices[5] = {1, 2, 3, 5, 6};
    for (int i = 0; i < 5; ++i) records[i] = {1, indices[i], p[indices[i]], 0};
    check(n60_graph_post_params(g, records, 5) == N60_STATUS_OK, "pair edit", rate);
}

// Renders `frames` of the test signal (hz 0 = DC, amplitude 0.01) from sample `*at`, and returns the peak over the amplitude.
double peakOf(n60_graph *g, double rate, double hz, uint64_t *at, size_t frames) {
    std::vector<float> in(frames);
    for (size_t i = 0; i < frames; ++i, ++*at) {
        in[i] = hz == 0 ? 0.01f : 0.01f * (float)std::sin(2.0 * M_PI * hz * (double)*at / rate);
    }
    double peak = 0;
    for (float v : run(g, in)) peak = std::fmax(peak, std::fabs((double)v));
    return peak / 0.01;
}

// Settled on `a`, then `steps` edits evenly from `a` to `b`, `apartSeconds` apart. Returns the peak from the first edit on,
// over the larger steady state of any transform on the way.
double editOvershoot(double rate, const Lt &a, const Lt &b, double hz, int steps, double apartSeconds, double offset) {
    float p[8];
    linkwitz(rate, a.f0, a.q0, a.fp, a.qp, p);
    n60_stage_desc st[1] = {stage(1, p, 8)};
    n60_graph *g = nullptr;
    if (build(rate, st, 1, &g) != N60_STATUS_OK) {
        check(false, "build step", rate);
        return 0;
    }
    uint64_t at = 0;
    peakOf(g, rate, hz, &at, (size_t)(rate * (1.0 + offset)));
    double steady = magnitude(rate, a, hz), peak = 0;
    for (int k = 1; k <= steps; ++k) {
        const double u = (double)k / steps;
        const Lt t = {a.f0 + u * (b.f0 - a.f0), a.q0 + u * (b.q0 - a.q0), a.fp + u * (b.fp - a.fp), a.qp + u * (b.qp - a.qp)};
        steady = std::fmax(steady, magnitude(rate, t, hz));
        linkwitz(rate, t.f0, t.q0, t.fp, t.qp, p);
        post(g, p, rate);
        peak = std::fmax(peak, peakOf(g, rate, hz, &at, (size_t)(rate * (k == steps ? 1.0 : apartSeconds))));
    }
    n60_graph_retire(g);
    return peak / steady;
}

void testPreparedStepDoesNotOvershoot(double rate) {
    const struct { const char *name; Lt a, b; } cases[] = {
        {"large down", {80, 0.7, 40, 0.7}, {20, 0.7, 10, 0.7}},
        {"large up", {20, 0.7, 10, 0.7}, {80, 0.7, 40, 0.7}},
        {"1 Hz", {40, 0.7, 20, 0.7}, {39, 0.7, 19, 0.7}},
        {"5 percent", {60, 0.7, 30, 0.7}, {57, 0.7, 28.5, 0.7}},
        {"target Q", {60, 0.7, 30, 0.7}, {60, 0.7, 30, 1.5}},
    };
    for (const auto &c : cases) {
        for (double hz : {0.0, 10.0, 40.0, 100.0}) {
            const double r = editOvershoot(rate, c.a, c.b, hz, 1, 0, hz == 0 ? 0 : 0.25 / hz);
            if (std::getenv("N60_PEQ_REPORT")) std::printf("G125 %6.0f %-10s %3.0f Hz  %.3f\n", rate, c.name, hz, r);
            check(r < 1.02, c.name, rate);
        }
    }
}

// A drag: an edit every 10 ms. It never overshoots, and it ends as a fresh graph of the last value does.
void testPreparedDragLandsOnTheLast(double rate) {
    const Lt a = {80, 0.7, 40, 0.7}, b = {20, 0.7, 10, 0.7};
    for (double hz : {0.0, 40.0}) {
        const double r = editOvershoot(rate, a, b, hz, 40, 0.01, 0);
        if (std::getenv("N60_PEQ_REPORT")) std::printf("G125 %6.0f drag       %3.0f Hz  %.3f\n", rate, hz, r);
        check(r < 1.02, "drag overshoot", rate);
    }
    float p[8], last[8];
    linkwitz(rate, a.f0, a.q0, a.fp, a.qp, p);
    linkwitz(rate, b.f0, b.q0, b.fp, b.qp, last);
    n60_stage_desc st[1] = {stage(1, p, 8)};
    n60_stage_desc want[1] = {stage(1, last, 8)};
    n60_graph *g = nullptr, *reference = nullptr;
    if (build(rate, st, 1, &g) != N60_STATUS_OK || build(rate, want, 1, &reference) != N60_STATUS_OK) {
        check(false, "build drag", rate);
        return;
    }
    for (int k = 1; k <= 30; ++k) {  // faster than a change can finish: only the newest value waits
        float q[8];
        linkwitz(rate, 80 - 2 * k, 0.7, 40 - k, 0.7, q);
        post(g, q, rate);
        run(g, std::vector<float>(64, 0.0f));
    }
    const std::vector<float> silence((size_t)(rate * 1.5), 0.0f);
    run(g, silence);
    run(reference, silence);
    const auto in = noise((size_t)(rate * 0.25));
    const auto expect = run(reference, in);
    check(maxDiff(run(g, in), std::vector<double>(expect.begin(), expect.end())) < 1e-4, "drag lands on the last value", rate);
    n60_graph_retire(g);
    n60_graph_retire(reference);
}
// The warm-up and the fade are counted in frames: the block size does not change the output, wherever they end.
void testPreparedWarmUpIgnoresBlockSize(double rate) {
    float p[8], q[8];
    linkwitz(rate, 80, 0.7, 40, 0.7, p);
    linkwitz(rate, 20, 0.7, 10, 0.7, q);
    const auto in = noise((size_t)(rate * 0.25));
    std::vector<float> out[2];
    const uint32_t blocks[2] = {512, 61};
    for (int k = 0; k < 2; ++k) {
        n60_stage_desc st[1] = {stage(1, p, 8)};
        n60_graph *g = nullptr;
        if (build(rate, st, 1, &g) != N60_STATUS_OK) {
            check(false, "build blocks", rate);
            return;
        }
        post(g, q, rate);
        out[k].resize(in.size());
        for (size_t off = 0; off < in.size(); off += blocks[k]) {
            const uint32_t n = (uint32_t)std::fmin((double)blocks[k], (double)(in.size() - off));
            const float *ip[1] = {in.data() + off};
            float *op[1] = {out[k].data() + off};
            n60_graph_process(g, ip, op, n);
        }
        n60_graph_retire(g);
    }
    check(out[0] == out[1], "warm-up independent of the block size", rate);
}
}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        testPreparedLiveEdit(rate);
        testPreparedIdleTail(rate);
        testPreparedEditDuringFade(rate);
        testPreparedBatchIsNotCut(rate);
        testPreparedStepDoesNotOvershoot(rate);
        testPreparedDragLandsOnTheLast(rate);
        testPreparedWarmUpIgnoresBlockSize(rate);
        const auto in = noise(4096);
        // Type 8: classic electrical Q, so the cookbook Q is Q / A.
        {
            const float p[4] = {8, 1500, 9, 2.0f};
            n60_stage_desc st[1] = {stage(1, p, 4)};
            n60_graph *g = nullptr;
            check(build(rate, st, 1, &g) == N60_STATUS_OK, "build type 8", rate);
            if (!g) continue;
            Bq c = peaking(rate, 1500, 9, 2.0 / std::pow(10.0, 9.0 / 40.0));
            std::vector<double> ref(in.size());
            for (size_t i = 0; i < in.size(); ++i) ref[i] = step(c, in[i]);
            check(maxDiff(run(g, in), ref) < 1e-5, "constant-Q parity", rate);
            n60_graph_retire(g);
        }
        // Types 9 and 10: the prepared biquad as numerator then denominator.
        {
            const double b0 = 1.02, b1 = -1.9, b2 = 0.9, a1 = -1.88, a2 = 0.885;
            const float p[8] = {9, (float)b0, (float)b1, (float)b2, 10, (float)a1, (float)a2, 0};
            n60_stage_desc st[1] = {stage(1, p, 8)};
            n60_graph *g = nullptr;
            check(build(rate, st, 1, &g) == N60_STATUS_OK, "build pair", rate);
            if (!g) continue;
            Bq c = {(float)b0, (float)b1, (float)b2, (float)a1, (float)a2};
            std::vector<double> ref(in.size());
            for (size_t i = 0; i < in.size(); ++i) ref[i] = step(c, in[i]);
            check(maxDiff(run(g, in), ref) < 1e-5, "prepared biquad parity", rate);
            n60_graph_retire(g);
        }
        // E23 S1b (E6 G31): the deviation form (type 10 fourth slot = 1) keeps a low-corner Linkwitz transform accurate where
        // the float form quantises its poles. 25 Hz zeros to 15 Hz poles; the double biquad is the reference.
        {
            const double f0 = 25, q0 = 0.7, fp = 15, qp = 0.6;
            const double k = 2.0 * rate, w0 = k * std::tan(M_PI * f0 / rate), wp = k * std::tan(M_PI * fp / rate);
            const double k2 = k * k, w02 = w0 * w0, wp2 = wp * wp, nd = (w0 / q0) * k, dd = (wp / qp) * k;
            const double A0 = k2 + dd + wp2;
            Bq ref0 = {(k2 + nd + w02) / A0, 2.0 * (w02 - k2) / A0, (k2 - nd + w02) / A0, 2.0 * (wp2 - k2) / A0, (k2 - dd + wp2) / A0};
            const double n0 = 4.0 * w02 / A0, n1 = (2.0 * nd - 4.0 * w02) / A0, n2 = (k2 - nd + w02) / A0;
            const double d0 = 4.0 * wp2 / A0, d1 = (2.0 * dd - 4.0 * wp2) / A0;
            const float dev[8] = {9, (float)n0, (float)n1, (float)n2, 10, (float)d0, (float)d1, 1};
            const float legacy[8] = {9, (float)ref0.b0, (float)ref0.b1, (float)ref0.b2, 10, (float)ref0.a1, (float)ref0.a2, 0};
            std::vector<float> tone((size_t)(rate * 0.4));
            for (size_t i = 0; i < tone.size(); ++i) tone[i] = 0.5f * (float)std::sin(2.0 * M_PI * 20.0 * (double)i / rate);
            Bq c = ref0;
            std::vector<double> ref(tone.size());
            for (size_t i = 0; i < tone.size(); ++i) ref[i] = step(c, tone[i]);
            double err[2] = {0, 0};
            const float *forms[2] = {dev, legacy};
            for (int f = 0; f < 2; ++f) {
                n60_stage_desc st[1] = {stage(1, forms[f], 8)};
                n60_graph *g = nullptr;
                const n60_status bs = build(rate, st, 1, &g);
                // The float form may be rejected outright at the high rates: its quantised poles leave the stability triangle.
                if (f == 1 && bs != N60_STATUS_OK) { err[1] = 1.0; continue; }
                check(bs == N60_STATUS_OK, "build deviation pair", rate);
                if (!g) continue;
                err[f] = maxDiff(run(g, tone), ref);
                n60_graph_retire(g);
            }
            {
                float bad[8] = {9, (float)n0, (float)n1, (float)n2, 10, (float)d0, (float)d1, 0.5f};
                n60_stage_desc bs[1] = {stage(1, bad, 8)};
                n60_graph *bg = nullptr;
                check(build(rate, bs, 1, &bg) != N60_STATUS_OK, "reject form slot other than 0 or 1", rate);
                if (bg) n60_graph_retire(bg);
            }
            check(err[0] < 2e-4, "deviation-form Linkwitz tracks the double reference", rate);
            if (rate >= 176400) check(err[0] * 4.0 < err[1] || err[1] < 2e-4, "deviation form beats float coefficients", rate);
        }
        // 40 peaking sections over three stages equal the sections run in order.
        {
            std::vector<float> a(64), b(64), c3(32);
            std::vector<Bq> chain;
            for (int k = 0; k < 40; ++k) {
                const float row[4] = {0, (float)(150.0 + 120.0 * k), (float)((k % 5) - 2), 1.1f};
                float *dst = k < 16 ? a.data() + 4 * k : k < 32 ? b.data() + 4 * (k - 16) : c3.data() + 4 * (k - 32);
                std::memcpy(dst, row, sizeof row);
                chain.push_back(peaking(rate, row[1], row[2], row[3]));
            }
            n60_stage_desc st[3] = {stage(1, a.data(), 64), stage(2, b.data(), 64), stage(3, c3.data(), 32)};
            n60_graph *g = nullptr;
            check(build(rate, st, 3, &g) == N60_STATUS_OK, "build chain", rate);
            if (!g) continue;
            std::vector<double> ref(in.size());
            for (size_t i = 0; i < in.size(); ++i) {
                double x = in[i];
                for (auto &c : chain) x = step(c, x);
                ref[i] = x;
            }
            check(maxDiff(run(g, in), ref) < 1e-5, "wide chain parity", rate);
            n60_graph_retire(g);
        }
        // Stray halves and out-of-range types are refused.
        {
            const float num[4] = {9, 1, 0, 0}, den[4] = {10, 0, 0, 0}, bad[4] = {15, 1000, 0, 1};
            const float nanPair[8] = {9, NAN, 0, 0, 10, 0, 0, 0};
            const float unstable[8] = {9, 1, 0, 0, 10, -2.5f, 1.2f, 0};
            const float *cases[5] = {num, den, bad, nanPair, unstable};
            const uint32_t counts[5] = {4, 4, 4, 8, 8};
            for (int k = 0; k < 5; ++k) {
                n60_stage_desc st[1] = {stage(1, cases[k], counts[k])};
                n60_graph *g = nullptr;
                const n60_status r = build(rate, st, 1, &g);
                check(r != N60_STATUS_OK, "refuses malformed section", rate);
                if (r == N60_STATUS_OK && g) n60_graph_retire(g);
            }
        }
    }
    if (failures) { std::fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    std::puts("peq wide: ok");
    return 0;
}
