// E38 S27: the Mono switch is the IMAGE stage's true-mono mode ((L+R)/2 to both outputs, one 5 ms smoother). The switch
// must never step: turned on, the matrix glides from stereo; turned off, a graph that still holds the (parked) IMAGE stage
// carries the running matrix across the swap and glides back, then parks bit-exact. A graph that DROPS the stage on the way
// off would step, which is why the app keeps the stage once Mono has been used. Eight standard rates.
// S27 part 3 (G161): once parked, the stage is dropped from the RUNNING graph with a 20 ms rebuild fade. With the linear law
// the output never leaves the input across the swap, whether the swap falls on a known block or arrives from a control thread
// while another thread renders; the equal-power law would swell the (identical) programme by 3 dB.
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

#include "n60/graph.h"

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f\n", what, rate); ++failures; }
}

n60_graph_desc makeDesc(double rate, const float *params, n60_stage_desc *st, bool withImage) {
    std::memset(st, 0, sizeof *st);
    st->structSize = sizeof *st;
    st->kind = N60_STAGE_IMAGE;
    st->stageId = 623;
    st->laneA = 0;
    st->laneB = 1;
    st->params = params;
    st->paramCount = 8;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = 2;
    d.stages = withImage ? st : nullptr;
    d.stageCount = withImage ? 1 : 0;
    return d;
}

void setFade(n60_graph *g, float ms, bool linear) {
    n60_rebuild_options o;
    std::memset(&o, 0, sizeof o);
    o.structSize = sizeof o;
    o.fadeMs = ms;
    o.reserved = linear ? 1u : 0u;
    if (n60_graph_set_rebuild_options(g, &o) != N60_STATUS_OK) { std::fprintf(stderr, "FAIL fade options\n"); ++failures; }
}

n60_graph *build(double rate, const float *params, bool withImage = true) {
    n60_stage_desc st;
    n60_graph_desc d = makeDesc(rate, params, &st, withImage);
    n60_graph *g = nullptr;
    if (n60_graph_build(&d, &g) != N60_STATUS_OK) return nullptr;
    setFade(g, 0.0f, false);  // the swap itself never fades: any smoothness here is the stage's own
    return g;
}

void publish(n60_graph *g, double rate, const float *params, bool withImage = true) {
    n60_stage_desc st;
    n60_graph_desc d = makeDesc(rate, params, &st, withImage);
    if (n60_graph_publish(g, &d) != N60_STATUS_OK) { std::fprintf(stderr, "publish failed\n"); ++failures; }
}

// Opposed polarity (a DC offset and a tone) so the mono sum nearly cancels and a hard switch is a step of about 0.3.
struct Sig { std::vector<float> l, r; size_t pos = 0; };
void next(Sig &s, double rate, size_t n) {
    s.l.resize(n);
    s.r.resize(n);
    for (size_t i = 0; i < n; ++i) {
        const double t = double(s.pos + i) / rate;
        s.l[i] = float(0.3 + 0.5 * std::sin(2 * M_PI * 220.0 * t));
        s.r[i] = float(-0.3 + 0.45 * std::sin(2 * M_PI * 220.0 * t + M_PI) + 0.05 * std::sin(2 * M_PI * 1300.0 * t));
    }
    s.pos += n;
}

struct Out { std::vector<float> l, r, inL, inR; };
void run(n60_graph *g, Sig &s, double rate, size_t frames, Out &o) {
    next(s, rate, frames);
    std::vector<float> ol(frames), orr(frames);
    for (size_t off = 0; off < frames; off += 512) {
        const uint32_t n = (uint32_t)std::fmin(512.0, double(frames - off));
        const float *ip[2] = {s.l.data() + off, s.r.data() + off};
        float *op[2] = {ol.data() + off, orr.data() + off};
        if (n60_graph_process(g, ip, op, n) != N60_STATUS_OK) { std::fprintf(stderr, "FAIL process\n"); ++failures; }
    }
    o.l.insert(o.l.end(), ol.begin(), ol.end());
    o.r.insert(o.r.end(), orr.begin(), orr.end());
    o.inL.insert(o.inL.end(), s.l.begin(), s.l.end());
    o.inR.insert(o.inR.end(), s.r.begin(), s.r.end());
}

// Largest sample-to-sample jump of the output, beyond the largest jump of the input channel it follows.
double maxStep(const std::vector<float> &v, size_t from) {
    double m = 0;
    for (size_t i = from + 1; i < v.size(); ++i) m = std::fmax(m, std::fabs(double(v[i]) - double(v[i - 1])));
    return m;
}

double worstError(const Out &o, size_t from) {
    double m = 0;
    for (size_t i = from; i < o.l.size(); ++i)
        m = std::fmax(m, std::fmax(std::fabs(double(o.l[i]) - o.inL[i]), std::fabs(double(o.r[i]) - o.inR[i])));
    return m;
}

uint64_t rebuildsCompleted(const n60_graph *g) {
    n60_rebuild_status s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    return n60_graph_get_rebuild_status(g, &s) == N60_STATUS_OK ? s.completed : 0;
}

// G161. Mono on, off (a live mode edit, as the app posts it), 100 ms for the glide to park, then the stage is dropped from the
// running graph with a 20 ms fade. Returns the largest |out - in| from the drop to 100 ms after it.
double dropWhileRunning(double rate, const float *mono, bool linear) {
    const size_t block = (size_t)(rate * 0.1) / 512 * 512 + 512;
    const float off[8] = {0, 0, 1, 200, 4000, 0, 1, 1};
    Sig s;
    Out o;
    n60_graph *g = build(rate, mono);
    check(g != nullptr, "build for the live drop", rate);
    if (!g) return 1;
    run(g, s, rate, block, o);
    n60_param_record rec[1] = {{623, 0, 0.0f, 0}};
    check(n60_graph_post_params(g, rec, 1) == N60_STATUS_OK, "post mono off", rate);
    run(g, s, rate, block, o);
    const size_t dropAt = o.l.size();
    const uint64_t before = rebuildsCompleted(g);
    setFade(g, 20.0f, linear);
    publish(g, rate, off, false);
    run(g, s, rate, block, o);
    check(rebuildsCompleted(g) == before + 1, "the drop completed while rendering", rate);
    n60_graph_retire(g);
    return worstError(o, dropAt);
}

// G161, two threads: a render thread runs blocks without pause while this thread drops the parked stage. Where the swap lands is
// up to the scheduler; the bound on every rendered sample is not.
void dropFromAnotherThread(double rate, const float *mono) {
    const size_t block = (size_t)(rate * 0.1) / 512 * 512 + 512;
    const float off[8] = {0, 0, 1, 200, 4000, 0, 1, 1};
    Sig s;
    Out o;
    n60_graph *g = build(rate, mono);
    check(g != nullptr, "build for the threaded drop", rate);
    if (!g) return;
    run(g, s, rate, block, o);
    n60_param_record rec[1] = {{623, 0, 0.0f, 0}};
    check(n60_graph_post_params(g, rec, 1) == N60_STATUS_OK, "post mono off", rate);
    run(g, s, rate, block, o);
    const uint64_t before = rebuildsCompleted(g);
    setFade(g, 20.0f, true);
    double worst = 0;  // the render thread's until it is joined
    std::atomic<uint32_t> rendered{0};
    std::atomic<bool> stop{false};
    std::thread render([&] {
        while (!stop.load(std::memory_order_acquire)) {
            // Renders for as long as the control thread needs, however late it is scheduled, and keeps only the worst error.
            Out one;
            run(g, s, rate, 512, one);
            worst = std::fmax(worst, worstError(one, 0));
            rendered.fetch_add(1, std::memory_order_release);
        }
    });
    while (rendered.load(std::memory_order_acquire) < 4) std::this_thread::yield();  // the render thread is under way
    publish(g, rate, off, false);
    for (int i = 0; i < 20000 && rebuildsCompleted(g) == before; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    const uint32_t done = rendered.load(std::memory_order_acquire);
    while (rendered.load(std::memory_order_acquire) < done + 4) std::this_thread::yield();  // and a few blocks past the swap
    stop.store(true, std::memory_order_release);
    render.join();
    check(rebuildsCompleted(g) == before + 1, "the threaded drop completed", rate);
    check(worst < 1e-6, "no sample leaves the input across a drop from another thread", rate);
    n60_graph_retire(g);
}
}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        const float off[8] = {0, 0, 1, 200, 4000, 0, 1, 1};
        const float mono[8] = {2, 0, 1, 200, 4000, 0, 1, 1};
        const size_t block = (size_t)(rate * 0.1) / 512 * 512 + 512;  // about 100 ms, a whole number of blocks
        Sig s;
        Out o;
        n60_graph *g = build(rate, off);
        check(g != nullptr, "build", rate);
        if (!g) continue;
        run(g, s, rate, block, o);
        const size_t onAt = o.l.size();
        publish(g, rate, mono);  // Mono on: same stage id, mode 2
        run(g, s, rate, block, o);
        const size_t offAt = o.l.size();
        publish(g, rate, off);   // Mono off: the stage is still in the graph, mode 0
        run(g, s, rate, block, o);

        // Settled on: both outputs equal (L+R)/2.
        double worstOn = 0;
        for (size_t i = onAt + block / 2; i < offAt; ++i) {
            const double e = 0.5 * (double(o.inL[i]) + double(o.inR[i]));
            worstOn = std::fmax(worstOn, std::fmax(std::fabs(o.l[i] - e), std::fabs(o.r[i] - e)));
        }
        check(worstOn < 5e-4, "mono output equals (L+R)/2 on both channels", rate);
        // Settled off: the stage has parked and stereo passes bit exact (G96: a stalled float matrix is snapped to the identity).
        check(worstError(o, offAt + block * 4 / 5) == 0.0, "off is bit exact stereo once the glide has parked", rate);
        // No step at either switch: the output's jump stays at the input's own slope plus the smoother's.
        const double inStep = std::fmax(maxStep(o.inL, 0), maxStep(o.inR, 0));
        check(maxStep(o.l, 0) < 2.0 * inStep + 2e-3 && maxStep(o.r, 0) < 2.0 * inStep + 2e-3, "no step at either switch", rate);
        n60_graph_retire(g);

        // The reason the stage is kept: dropping it on the way off steps by about |L-R|/2.
        Sig s2;
        Out o2;
        n60_graph *d = build(rate, mono);
        run(d, s2, rate, block, o2);
        publish(d, rate, off, false);
        run(d, s2, rate, 512, o2);
        check(std::fabs(double(o2.l[block]) - double(o2.l[block - 1])) > 0.2, "dropping the stage steps (documents why it is kept)", rate);
        n60_graph_retire(d);

        // G161: dropping the parked stage from the running graph.
        const double linearErr = dropWhileRunning(rate, mono, true);
        check(linearErr < 1e-6, "dropping the parked stage never leaves the input (linear fade)", rate);
        check(dropWhileRunning(rate, mono, false) > 0.05, "an equal-power fade would swell (documents why the app asks for the linear law)", rate);
        dropFromAnotherThread(rate, mono);
        std::printf("rate %.0f: done, live drop within %.2g of the input\n", rate, linearErr);
    }
    return failures == 0 ? 0 : 1;
}
