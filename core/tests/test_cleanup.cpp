// E6 S12a: behaviour of the CLEANUP stage at the eight standard rates: DC removal, infrasonic attenuation, mains notch
// depth, live parameter posting (enable edge, retune continuity), detector readback, validation, and the 26 parameter
// layout. Kernel parity is in test_cleanup_parity.c.
#include "snapshot.hpp"

#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "stages_cleanup.hpp"

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f\n", what, rate); ++failures; }
}

struct Params {
    float p[26];
    Params() { std::memset(p, 0, sizeof p); p[2] = 20; p[3] = 1; p[5] = 50; p[6] = 3; p[7] = 20; p[9] = 50; for (int i = 10; i < 26; ++i) p[i] = -30; }
};

n60_graph *build(double rate, const Params &pp, n60_status *st = nullptr, uint32_t paramCount = 26, uint32_t laneA = 0,
                 uint32_t laneB = 1, uint32_t channels = 2) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_CLEANUP;
    s.stageId = 7;
    s.laneA = laneA;
    s.laneB = laneB;
    s.params = pp.p;
    s.paramCount = paramCount;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = channels;
    d.stages = &s;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    const n60_status r = n60_graph_build(&d, &g);
    if (st) *st = r;
    return r == N60_STATUS_OK ? g : nullptr;
}

void run(n60_graph *g, std::vector<float> &l, std::vector<float> &r) {
    std::vector<float> ol(l.size()), orr(r.size());
    for (size_t off = 0; off < l.size(); off += 512) {
        const uint32_t n = (uint32_t)std::fmin(512.0, (double)(l.size() - off));
        const float *ip[2] = {l.data() + off, r.data() + off};
        float *op[2] = {ol.data() + off, orr.data() + off};
        n60_graph_process(g, ip, op, n);
    }
    l = ol;
    r = orr;
}

double rmsTail(const std::vector<float> &v, size_t from) {
    double s = 0;
    for (size_t i = from; i < v.size(); ++i) s += (double)v[i] * v[i];
    return std::sqrt(s / (double)(v.size() - from));
}

std::vector<float> sine(double rate, double hz, double amp, double dc, size_t n) {
    std::vector<float> v(n);
    for (size_t i = 0; i < n; ++i) v[i] = (float)(dc + amp * std::sin(2.0 * M_PI * hz * (double)i / rate));
    return v;
}
// ---- E38 S49 (G191): the tracker, alone and behind the detector.

n60_mains_tracker freshTracker() {
    n60_mains_tracker t;
    std::memset(&t, 0, sizeof t);
    t.structSize = sizeof t;
    return t;
}

// Feeds readings, one new window each, moving the notch as told. Returns how often it moved.
int feed(n60_mains_tracker &t, uint32_t &window, double &notch, std::vector<double> hz, float confidence = 0.9f) {
    int moved = 0;
    for (const double f : hz) {
        n60_mains_readback m{};
        m.structSize = sizeof m;
        m.frequencyHz = (float)f;
        m.confidence = confidence;
        m.windows = ++window;
        double to = -1;
        check(n60_mains_tracker_update(&t, &m, notch, &to) == N60_STATUS_OK, "tracker status", f);
        if (to > 0) { notch = to; ++moved; }
    }
    return moved;
}

void trackerRule() {
    uint32_t w = 0;
    double notch = 60;
    n60_mains_tracker t = freshTracker();
    check(feed(t, w, notch, {60.2, 60.2, 60.2}) == 0, "the first reading only starts it", notch);
    check(feed(t, w, notch, {60.2}) == 1 && std::fabs(notch - 60.2) < 1e-4, "three that agree move it", notch);
    check(feed(t, w, notch, {60.21, 60.22, 60.2, 60.21, 60.2}) == 0, "not for less than 0.03 Hz", notch);
    check(feed(t, w, notch, {60.4, 60.3, 60.5, 60.3, 60.45, 60.3, 60.42}) == 0, "not while they disagree", notch);
    check(feed(t, w, notch, std::vector<double>(12, 60.4), 0.69f) == 0, "not below the confidence", notch);
    check(feed(t, w, notch, std::vector<double>(12, 60.6)) == 0, "not outside its reach", notch);
    check(feed(t, w, notch, std::vector<double>(12, NAN)) == 0, "not for a NaN", notch);
    check(feed(t, w, notch, {59.7, 59.7, 59.7, 59.7, 59.7}) == 0, "a larger step needs six", notch);
    check(feed(t, w, notch, {59.7}) == 1 && std::fabs(notch - 59.7) < 1e-4, "and moves then", notch);
    // The reach is counted from where it began (60), not from where the notch is now.
    check(feed(t, w, notch, std::vector<double>(12, 59.4)) == 0, "never walks away in steps", notch);
    // The same window again is no second reading.
    n60_mains_readback m{};
    m.structSize = sizeof m; m.frequencyHz = 59.9f; m.confidence = 1; m.windows = ++w;
    double to = -1;
    for (int k = 0; k < 10; ++k) check(n60_mains_tracker_update(&t, &m, notch, &to) == N60_STATUS_OK && to == 0, "one window counts once", k);
    // Detect moved the notch: it starts over around the new frequency.
    notch = 61.5;
    check(feed(t, w, notch, {61.7, 61.7, 61.7}) == 0 && feed(t, w, notch, {61.7}) == 1, "follows from a notch moved by hand", notch);
    // Notes near mains frequency, held long and clean (A = 440 and 432 Hz, G1 to B1).
    for (const double base : {50.0, 60.0}) {
        for (const double a4 : {432.0, 440.0}) {
            for (int note = 31; note <= 35; ++note) {
                n60_mains_tracker b = freshTracker();
                double at = base;
                const double hz = a4 * std::pow(2.0, (note - 69) / 12.0);
                check(feed(b, w, at, std::vector<double>(30, hz)) == 0, "a bass note does not move it", hz);
            }
        }
    }
    double out = 0;
    check(n60_mains_tracker_update(nullptr, &m, 50, &out) == N60_STATUS_BAD_ARGUMENT, "null tracker", 0);
    check(n60_mains_tracker_update(&t, nullptr, 50, &out) == N60_STATUS_BAD_ARGUMENT, "null reading", 0);
    check(n60_mains_tracker_update(&t, &m, 50, nullptr) == N60_STATUS_BAD_ARGUMENT, "null result", 0);
    check(n60_mains_tracker_update(&t, &m, NAN, &out) == N60_STATUS_BAD_ARGUMENT, "NaN notch", 0);
    check(n60_mains_tracker_update(&t, &m, 39, &out) == N60_STATUS_BAD_ARGUMENT, "notch out of range", 0);
    t.structSize = 8;
    check(n60_mains_tracker_update(&t, &m, 50, &out) == N60_STATUS_ABI_MISMATCH, "struct size", 0);
}

// The detector and the tracker together, as the app runs them: a reading every second, a retune posted as one live parameter.
void trackThroughTheGraph(double rate) {
    Params pp; pp.p[4] = 1; pp.p[5] = 50; pp.p[8] = 1; pp.p[9] = 50;
    n60_graph *g = build(rate, pp);
    n60_mains_tracker t = freshTracker();
    double notch = 50, phaseHum = 0, phaseBass = 0;
    int moves = 0;
    n60_mains_readback m{};
    m.structSize = sizeof m;
    const size_t n = (size_t)rate;
    std::vector<float> l(n), r(n);
    // `hum` and `bass` in Hz (0 = none); returns the output RMS of the last tenth.
    auto second = [&](double hum, double bass) {
        for (size_t i = 0; i < n; ++i) {
            phaseHum += 2 * M_PI * hum / rate;
            phaseBass += 2 * M_PI * bass / rate;
            l[i] = r[i] = (float)((hum > 0 ? 0.05 * std::sin(phaseHum) : 0) + (bass > 0 ? 0.4 * std::sin(phaseBass) : 0));
        }
        run(g, l, r);
        check(n60_graph_read_mains(g, 7, &m) == N60_STATUS_OK, "read mains", rate);
        double to = 0;
        check(n60_mains_tracker_update(&t, &m, notch, &to) == N60_STATUS_OK, "track", rate);
        if (to > 0) {
            ++moves;
            notch = to;
            n60_param_record rec = {7, 5, (float)to, 0};
            check(n60_graph_post_params(g, &rec, 1) == N60_STATUS_OK, "post the retune", rate);
        }
        return rmsTail(l, n * 9 / 10);
    };
    // The hum drifts from 50 to 50.3 Hz in 0.02 Hz steps a second, then stays.
    for (int k = 0; k <= 15; ++k) second(50 + 0.02 * k, 0);
    double left = 0;
    for (int k = 0; k < 6; ++k) left = second(50.3, 0);
    check(std::fabs(notch - 50.3) < 0.06 && moves >= 2, "follows a drift", rate);
    check(left < 0.05 * 0.7071 * 0.2, "and keeps the hum out", rate);
    const uint32_t windows = m.windows;
    check(windows >= 20 && windows <= 23, "one window a second", rate);
    // A bass line around it, each note held for four seconds, then one note for ten.
    // A steady, loud tone that folds onto 50 Hz, and what folds near it: not one move (E38 S50, G195).
    const double settled = notch, folded = rate / std::round(rate / 1000.0);
    for (const double tone : {folded + 50.0, folded - 50.0, folded + 50.4, 1050.0, 950.0}) for (int k = 0; k < 7; ++k) second(0, tone);
    check(notch == settled, "a tone near 1 kHz does not move it", rate);
    const double before = notch;
    for (const double bass : {48.9994, 51.9131, 46.2493, 55.0}) for (int k = 0; k < 4; ++k) second(0, bass);
    for (int k = 0; k < 10; ++k) second(0, 48.9994);
    check(notch == before, "a bass line does not drag it", rate);
    // The count goes on across a rebuild, and starts over when the detector is switched off and on.
    const uint32_t counted = m.windows;
    pp.p[10] = -20;
    n60_stage_desc s{};
    s.structSize = sizeof s; s.kind = N60_STAGE_CLEANUP; s.stageId = 7; s.laneB = 1; s.params = pp.p; s.paramCount = 26;
    n60_graph_desc d{};
    d.structSize = sizeof d; d.abiVersion = N60_GRAPH_ABI_VERSION; d.sampleRate = rate; d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = 2; d.stages = &s; d.stageCount = 1;
    check(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish", rate);
    second(50, 0);
    second(50, 0);
    check(m.windows > counted, "the count continues over a rebuild", rate);
    n60_param_record off = {7, 8, 0.0f, 0}, on = {7, 8, 1.0f, 0};
    check(n60_graph_post_params(g, &off, 1) == N60_STATUS_OK, "detector off", rate);
    second(50, 0);
    const uint32_t stopped = m.windows;
    second(50, 0);
    check(m.windows == stopped, "no windows while it is off", rate);
    check(n60_graph_post_params(g, &on, 1) == N60_STATUS_OK, "detector on", rate);
    second(50, 0);
    second(50, 0);
    check(m.windows >= 1 && m.windows <= 2, "counts from the start again", rate);
    n60_graph_retire(g);
}
// ---- E38 S50 (G195): the detector's low-pass ahead of its decimation.

// Steady tones, played for `seconds`; the last finished window. The output is compared with the input: nothing but the detector is on.
struct Tone { double hz, amp; };
n60_mains_readback detect(double rate, double centre, std::vector<Tone> tones, double seconds = 2.05) {
    Params pp; pp.p[8] = 1; pp.p[9] = (float)centre;
    n60_graph *g = build(rate, pp);
    const size_t n = (size_t)(rate * seconds);
    std::vector<float> l(n);
    for (const Tone &t : tones) {
        for (size_t i = 0; i < n; ++i) l[i] += (float)(t.amp * std::sin(2.0 * M_PI * t.hz * (double)i / rate + 0.3));
    }
    std::vector<float> r = l;
    const std::vector<float> in = l;
    run(g, l, r);
    check(l == in && r == in, "the detector leaves the sound alone", rate);
    n60_mains_readback m{};
    m.structSize = sizeof m;
    check(n60_graph_read_mains(g, 7, &m) == N60_STATUS_OK && m.windows == 2, "two windows", rate);
    n60_graph_retire(g);
    return m;
}

void detectorHearsOnlyTheMainsRange(double rate) {
    const double fs = rate / std::round(rate / 1000.0);  // what the detector decimates to
    for (const double mains : {50.0, 60.0}) {
        // Every tone that folds onto the mains frequency, by the nominal and by the exact decimated rate, up to 20 kHz.
        std::vector<double> folds = {1000 - mains, 1000 + mains};
        for (const double k : {1.0, 2.0, 3.0, 5.0, 10.0, 19.0}) {
            folds.push_back(k * fs - mains);
            folds.push_back(k * fs + mains);
        }
        for (const double hz : folds) {
            const n60_mains_readback alone = detect(rate, mains, {{hz, 0.5}});
            check(alone.confidence < 0.01f, "a tone that folds onto the mains is not hum", hz);
        }
        // The hum is still read with a much louder one of those on top, at its own frequency; it is not taken for dominant.
        const n60_mains_readback both = detect(rate, mains, {{mains + 0.3, 0.05}, {fs + mains, 0.5}});
        check(std::fabs(both.frequencyHz - (mains + 0.3)) < 0.05 && both.confidence < 0.05f, "finds the hum under it", rate);
        // Hum alone, and with its harmonics up to the 16th at a fifth of the level each.
        const n60_mains_readback hum = detect(rate, mains, {{mains + 0.3, 0.05}});
        check(std::fabs(hum.frequencyHz - (mains + 0.3)) < 0.05 && hum.confidence > 0.7f, "hum", rate);
        std::vector<Tone> buzz = {{mains, 0.05}};
        for (int k = 2; k <= 16; ++k) buzz.push_back({mains * k, 0.01});
        const n60_mains_readback rich = detect(rate, mains, buzz);
        // Its share of the power is 1 / (1 + 15 / 25) = 0.625.
        check(std::fabs(rich.frequencyHz - mains) < 0.05 && rich.confidence > 0.5f && rich.confidence < 0.65f, "hum with harmonics", rate);
        // As confident at the edge of the search range as in the middle: the droop of the filter is taken out.
        const n60_mains_readback edge = detect(rate, mains, {{mains - 2.5, 0.05}});
        check(std::fabs(edge.frequencyHz - (mains - 2.5)) < 0.05 && std::fabs(edge.confidence - hum.confidence) < 0.05f, "edge of the range", rate);
        // The level floor (-78 dBFS) stays.
        check(detect(rate, mains, {{mains, 0.0001}}).confidence == 0.0f, "below the floor", rate);
    }
}

// E38 S50 (G196): two graphs of one latency that go over at different moments (an EQ edit): each keeps what the reader heard of it.
void countsOfTwoGraphs() {
    n60::HeldCount live{}, next{};
    live.begin();
    next.begin();
    live.all += 100;
    uint64_t given = live.take(nullptr);
    next.hear(live);
    next.all += 50;
    given += live.take(&next);
    check(given == 150, "an over that only the new graph plays counts", (double)given);
    // The later graph: what the other one counted is not new when it comes, the rest is.
    next.follow(live);
    next.begin();
    check(next.take(nullptr) == 0 && next.given == 0, "nothing ahead", 0);
    next.given = 30;
    next.all += 20;
    check(next.take(nullptr) == 0, "the rest of the burst", 0);
    next.begin();  // another change starts meanwhile: 10 are still to come
    next.all += 25;
    check(next.take(nullptr) == 15, "and what goes beyond it", 0);
    // A new graph 10 frames ahead of one that still has 40 to repeat never plays what that one plays in its first 10 frames.
    n60::HeldCount late{}, early{};
    late.given = 40;
    late.begin();
    early.begin(late, 10);
    late.all += 25;
    early.all += 10;
    early.miss(late, 8, 8);
    check(late.take(nullptr) == 0 && early.since() == 35, "what the earlier graph never plays", (double)early.since());
    late.all += 5 + 10;  // the old burst to the end: 5 before the early graph's first frame, 10 it plays itself
    early.miss(late, 16, 8);
    check(early.since() == 40, "the block in which the lead ends", (double)early.since());
    early.all += 7;  // a new burst
    early.hear(late);
    check(late.take(&early) == 7, "only the new burst is new", (double)early.since());
}
}  // namespace

int main() {
    countsOfTwoGraphs();
    trackerRule();
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        trackThroughTheGraph(rate);
        detectorHearsOnlyTheMainsRange(rate);
        const size_t n = (size_t)(rate * 1.5);
        // DC removal.
        {
            Params pp; pp.p[0] = 1;
            n60_graph *g = build(rate, pp);
            check(g != nullptr, "build dc", rate);
            auto l = sine(rate, 1000, 0.0, 0.2, n), r = l;
            run(g, l, r);
            check(rmsTail(l, n - (size_t)(rate * 0.2)) < 0.01, "dc removed", rate);
            n60_graph_retire(g);
        }
        // Infrasonic: 5 Hz well down, 1 kHz untouched.
        {
            Params pp; pp.p[1] = 1; pp.p[3] = 2;
            n60_graph *g = build(rate, pp);
            auto l = sine(rate, 5, 0.5, 0, n), r = sine(rate, 1000, 0.5, 0, n);
            run(g, l, r);
            check(rmsTail(l, n / 2) < 0.5 * 0.7071 * 0.02, "infrasonic 5 Hz down >34 dB", rate);
            check(std::fabs(rmsTail(r, n / 2) - 0.5 * 0.7071) < 0.01, "infrasonic passband", rate);
            n60_graph_retire(g);
        }
        // Mains notch: 50 Hz at -30 dB, 200 Hz clear.
        {
            Params pp; pp.p[4] = 1;
            n60_graph *g = build(rate, pp);
            auto l = sine(rate, 50, 0.5, 0, n), r = sine(rate, 400, 0.5, 0, n);
            run(g, l, r);
            check(rmsTail(l, n / 2) < 0.5 * 0.7071 * 0.06, "notch depth at 50 Hz", rate);
            check(std::fabs(rmsTail(r, n / 2) - 0.5 * 0.7071) < 0.01, "notch passband", rate);
            n60_graph_retire(g);
        }
        // Live enable and retune: no discontinuity above the signal slew, detector finds 50 Hz.
        {
            Params pp; pp.p[8] = 1;
            n60_graph *g = build(rate, pp);
            auto l = sine(rate, 50, 0.3, 0, n / 2), r = l;
            run(g, l, r);
            n60_param_record rec[2] = {{7, 4, 1.0f, 0}, {7, 5, 60.0f, 0}};
            check(n60_graph_post_params(g, rec, 2) == N60_STATUS_OK, "post live params", rate);
            auto l2 = sine(rate, 60, 0.3, 0, n / 2), r2 = l2;
            run(g, l2, r2);
            double worst = 0;
            for (size_t i = 1; i < l2.size(); ++i) worst = std::fmax(worst, std::fabs((double)l2[i] - l2[i - 1]));
            check(worst < 0.3 * 2 * M_PI * 60.0 / rate * 3.0 + 1e-3, "retune continuity", rate);
            n60_mains_readback mr; std::memset(&mr, 0, sizeof mr); mr.structSize = sizeof mr;
            check(n60_graph_read_mains(g, 7, &mr) == N60_STATUS_OK, "read mains", rate);
            n60_param_record bad[1] = {{7, 5, 99.0f, 0}};
            check(n60_graph_post_params(g, bad, 1) != N60_STATUS_OK, "reject out-of-range live param", rate);
            n60_graph_retire(g);
        }
        // Detector locks on a 50 Hz tone after the window fills.
        {
            Params pp; pp.p[8] = 1;
            n60_graph *g = build(rate, pp);
            auto l = sine(rate, 50, 0.3, 0, (size_t)(rate * 2.2)), r = l;
            run(g, l, r);
            n60_mains_readback mr; std::memset(&mr, 0, sizeof mr); mr.structSize = sizeof mr;
            n60_graph_read_mains(g, 7, &mr);
            check(std::fabs(mr.frequencyHz - 50.0f) < 0.1f && mr.confidence > 0.1f, "detector finds 50 Hz", rate);
            n60_graph_retire(g);
        }
        // ABI v29: one lane (laneA == laneB), the centre lane of an N-channel layout. DC leaves that lane only, and the
        // result equals the left output of the same stage on a pair.
        {
            Params pp; pp.p[0] = 1; pp.p[1] = 1; pp.p[2] = 20;
            n60_status st = N60_STATUS_OK;
            n60_graph *one = build(rate, pp, &st, 26, 2, 2, 3);
            check(one != nullptr, "build single lane", rate);
            n60_graph *pair = build(rate, pp);
            check(pair != nullptr, "build pair", rate);
            if (one && pair) {
                const size_t m = (size_t)(rate * 0.5);
                std::vector<float> sig = sine(rate, 1000.0, 0.3, 0.2, m);
                std::vector<float> a(m, 0.1f), b(m, 0.0f), c = sig;
                std::vector<float> oa(m), ob(m), oc(m);
                std::vector<float> pl = sig, pr = sig;
                for (size_t off = 0; off < m; off += 512) {
                    const uint32_t cnt = (uint32_t)std::fmin(512.0, (double)(m - off));
                    const float *ip[3] = {a.data() + off, b.data() + off, c.data() + off};
                    float *op[3] = {oa.data() + off, ob.data() + off, oc.data() + off};
                    n60_graph_process(one, ip, op, cnt);
                }
                run(pair, pl, pr);
                bool same = true, untouched = true;
                for (size_t i = 0; i < m; ++i) {
                    if (oc[i] != pl[i]) same = false;
                    if (oa[i] != 0.1f || ob[i] != 0.0f) untouched = false;
                }
                check(same, "single lane equals the pair's left", rate);
                check(untouched, "other lanes untouched", rate);
                check(rmsTail(oc, m / 2) > 0.1 && std::fabs([&] { double mean = 0; for (size_t i = m / 2; i < m; ++i) mean += oc[i]; return mean / (double)(m - m / 2); }()) < 0.01, "single lane removes DC", rate);
            }
        }
        // E23 S1b (E6 G37): the whole-buffer settled pass and the per-sample loop give identical bits. Block sizes of 512 and
        // 37 frames split the signal at different points, so the settled switch happens mid-block in one and on a block
        // edge in the other, and a live retune in the middle crosses back to the per-sample loop.
        {
            Params pp; pp.p[0] = 1; pp.p[1] = 1; pp.p[2] = 20; pp.p[3] = 2; pp.p[4] = 1; pp.p[8] = 1;
            const size_t m = (size_t)(rate * 0.6);
            std::vector<float> sig = sine(rate, 50.0, 0.3, 0.1, m);
            for (size_t i = 0; i < m; ++i) sig[i] += 0.1f * (float)std::sin(2.0 * M_PI * 1000.0 * (double)i / rate);
            std::vector<float> out[2], outR[2];
            std::vector<float> sigR = sine(rate, 60.0, 0.2, -0.05, m);
            const uint32_t blocks[2] = {512, 37};
            for (int v = 0; v < 2; ++v) {
                n60_graph *g = build(rate, pp);
                check(g != nullptr, "build bit-identity", rate);
                if (!g) break;
                out[v].assign(m, 0.0f);
                outR[v].assign(m, 0.0f);
                const std::vector<float> &inR = sigR;
                for (size_t off = 0; off < m; off += blocks[v]) {
                    if (off >= m / 2 && off - blocks[v] < m / 2) {
                        n60_param_record rec[1] = {{7, 5, 60.0f, 0}};
                        n60_graph_post_params(g, rec, 1);
                    }
                    const uint32_t cnt = (uint32_t)std::fmin((double)blocks[v], (double)(m - off));
                    const float *ip[2] = {sig.data() + off, inR.data() + off};
                    float tmp[512], tmp2[512];
                    float *op[2] = {tmp, tmp2};
                    n60_graph_process(g, ip, op, cnt);
                    std::memcpy(out[v].data() + off, tmp, cnt * sizeof(float));
                    std::memcpy(outR[v].data() + off, tmp2, cnt * sizeof(float));
                }
                n60_graph_retire(g);
            }
            // The retune lands on different frames in the two runs, so compare only the stretch before it.
            const size_t pre = m / 2 - 512;
            check(out[0].size() == m && out[1].size() == m && std::memcmp(out[0].data(), out[1].data(), pre * sizeof(float)) == 0 &&
                      std::memcmp(outR[0].data(), outR[1].data(), pre * sizeof(float)) == 0,
                  "whole-buffer pass is bit-identical across block sizes, both channels", rate);
        }
        // E23 S1c (G5): the whole-buffer pass against the per-sample loop itself (the hook forces the loop), same blocks,
        // every section on, both channels, bit for bit.
        {
            Params pp; pp.p[0] = 1; pp.p[1] = 1; pp.p[2] = 20; pp.p[3] = 2; pp.p[4] = 1; pp.p[8] = 1;
            const size_t m = (size_t)(rate * 0.5);
            std::vector<float> outL[2], outR[2];
            for (int v = 0; v < 2; ++v) {
                n60::setCleanupBulkPassEnabledForTesting(v == 0);
                std::vector<float> l = sine(rate, 50.0, 0.3, 0.1, m), r = sine(rate, 60.0, 0.2, -0.05, m);
                for (size_t i = 0; i < m; ++i) l[i] += 0.1f * (float)std::sin(2.0 * M_PI * 1000.0 * (double)i / rate);
                n60_graph *g = build(rate, pp);
                check(g != nullptr, "build bulk vs per-sample", rate);
                if (!g) break;
                run(g, l, r);
                n60_graph_retire(g);
                outL[v] = l;
                outR[v] = r;
            }
            n60::setCleanupBulkPassEnabledForTesting(true);
            check(outL[0].size() == m && outL[1].size() == m && std::memcmp(outL[0].data(), outL[1].data(), m * sizeof(float)) == 0 &&
                      std::memcmp(outR[0].data(), outR[1].data(), m * sizeof(float)) == 0,
                  "whole-buffer pass is bit-identical to the per-sample loop", rate);
        }
        // Validation.
        {
            Params pp; n60_status st; pp.p[5] = 90;
            check(build(rate, pp, &st) == nullptr && st != N60_STATUS_OK, "reject fundamental 90", rate);
            Params q; q.p[3] = 3;
            check(build(rate, q, &st) == nullptr && st != N60_STATUS_OK, "reject slope 3", rate);
            Params s;
            check(build(rate, s, &st, 25) == nullptr && st != N60_STATUS_OK, "reject short params", rate);
        }
    }
    if (failures) return 1;
    std::puts("n60core cleanup: ok");
    return 0;
}
