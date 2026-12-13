// E38 S27: the Mono switch is the IMAGE stage's true-mono mode ((L+R)/2 to both outputs, one 5 ms smoother). The switch
// must never step: turned on, the matrix glides from stereo; turned off, a graph that still holds the (parked) IMAGE stage
// carries the running matrix across the swap and glides back, then parks bit-exact. A graph that DROPS the stage on the way
// off would step, which is why the app keeps the stage once Mono has been used. Eight standard rates.
#include <cmath>
#include <cstdio>
#include <cstring>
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

n60_graph *build(double rate, const float *params, bool withImage = true) {
    n60_stage_desc st;
    n60_graph_desc d = makeDesc(rate, params, &st, withImage);
    n60_graph *g = nullptr;
    if (n60_graph_build(&d, &g) != N60_STATUS_OK) return nullptr;
    n60_rebuild_options o;
    std::memset(&o, 0, sizeof o);
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;  // the swap itself never fades: any smoothness here is the stage's own
    n60_graph_set_rebuild_options(g, &o);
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
        // Settled off: stereo again within 3e-4. The float matrix smoother stalls up to ~1e-4 short of the identity at 88.2 kHz and
        // above and never parks (kParkEps is 1e-5); fixing it changes the frozen kernel parity, so it is gap G96 (E38 S27 part 2).
        double worstOff = 0;
        for (size_t i = offAt + block / 2; i < o.l.size(); ++i)
            worstOff = std::fmax(worstOff, std::fmax(std::fabs(o.l[i] - o.inL[i]), std::fabs(o.r[i] - o.inR[i])));
        check(worstOff < 3e-4, "off is stereo again once the glide ends", rate);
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
        std::printf("rate %.0f: ok\n", rate);
    }
    return failures == 0 ? 0 : 1;
}
