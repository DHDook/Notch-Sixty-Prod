/*
 * E6 S8c: behavioural harness for the ABI v8 readbacks (n60_graph_read_dynamics and
 * n60_graph_read_over_range) through the C ABI at the eight standard rates:
 *  - compressor and expander gain reduction against the static gain law (closed form),
 *  - linked and unlinked lane groups,
 *  - protection true-peak on an inter-sample-peak tone (a sine at fs/4, phase 45 degrees: its samples
 *    reach 0.707 of the amplitude, its true peak is the full amplitude), limiter reduction and the
 *    guard flag,
 *  - over-range counts on a clipped burst,
 *  - denoiser and pause gate state (ABI v70) against what comes out,
 *  - limiter switched off and on again during playback,
 *  - reset-on-read, argument validation.
 */
#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "n60/graph.h"

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static int failures = 0;

#define CHECK(cond, ...) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
        failures++; \
    } \
} while (0)

#define BLOCK 512u

static n60_stage_desc stage(uint32_t kind, uint32_t id, uint32_t lane, uint64_t mask, const float *params, uint32_t np) {
    n60_stage_desc s;
    memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneA = lane;
    s.laneMask = mask;
    s.params = params;
    s.paramCount = np;
    return s;
}

static n60_graph *build(double rate, uint32_t ch, const n60_stage_desc *st, uint32_t n) {
    n60_graph_desc d;
    memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = BLOCK;
    d.inputChannels = d.outputChannels = ch;
    d.stages = st;
    d.stageCount = n;
    n60_graph *g = NULL;
    n60_status s = n60_graph_build(&d, &g);
    CHECK(s == N60_STATUS_OK && g, "build %d at %.0f", s, rate);
    return g;
}

/* Renders `frames` frames of `ch` lanes whose samples come from fn(lane, absoluteIndex), in BLOCK chunks. */
typedef float (*SignalFn)(uint32_t lane, uint64_t i, double rate, const double *arg);
static void run(n60_graph *g, uint32_t ch, uint64_t from, uint64_t frames, SignalFn fn, double rate, const double *arg) {
    static float in[N60_GRAPH_MAX_CHANNELS][BLOCK], out[N60_GRAPH_MAX_CHANNELS][BLOCK];
    const float *ip[N60_GRAPH_MAX_CHANNELS];
    float *op[N60_GRAPH_MAX_CHANNELS];
    for (uint32_t c = 0; c < ch; c++) { ip[c] = in[c]; op[c] = out[c]; }
    for (uint64_t pos = 0; pos < frames; pos += BLOCK) {
        uint32_t n = frames - pos < BLOCK ? (uint32_t)(frames - pos) : BLOCK;
        for (uint32_t c = 0; c < ch; c++)
            for (uint32_t i = 0; i < n; i++) in[c][i] = fn(c, from + pos + i, rate, arg);
        CHECK(n60_graph_process(g, ip, op, n) == N60_STATUS_OK, "process");
    }
}

static float dcSignal(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)i; (void)rate;
    return (float)arg[lane];
}
/* Sine at fs/4 with a 45 degree phase: every sample is +-0.7071 * amplitude, the true peak is the amplitude. */
static float isp(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)rate;
    static const double s[4] = {0.70710678118654752, 0.70710678118654752, -0.70710678118654752, -0.70710678118654752};
    return (float)(arg[lane] * s[i & 3]);
}
/* Silence with a burst of 100 samples at 1.5 in frames [1000, 1100). */
static float burst(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)lane; (void)rate; (void)arg;
    return (i >= 1000 && i < 1100) ? 1.5f : 0.0f;
}

static double db(double lin) { return 20.0 * log10(lin); }

static n60_dynamics_readback readDyn(n60_graph *g, uint32_t id, uint32_t lane, n60_status *st) {
    n60_dynamics_readback r;
    memset(&r, 0, sizeof r);
    r.structSize = sizeof r;
    n60_status s = n60_graph_read_dynamics(g, id, lane, &r);
    if (st) *st = s;
    return r;
}

static void testCompressor(double rate) {
    /* threshold -20 dB, ratio 4, hard knee, attack 1 ms, release 50 ms, no make-up, feed-forward, linked */
    const float linked[10] = {-20, 4, 0, 1, 50, 0, 0, 0, 0, 1};
    const float unlinked[10] = {-20, 4, 0, 1, 50, 0, 0, 0, 0, 0};
    const uint64_t settle = (uint64_t)(rate * 0.4);
    /* DC 0.5 is -6.0206 dBFS: 13.979 dB over, so the static reduction is 13.979 * (1 - 1/4) = 10.484 dB. */
    const double expected = (db(0.5) + 20.0) * 0.75;
    {
        n60_stage_desc st = stage(N60_STAGE_COMPRESSOR, 10, 0, 3, linked, 10);
        n60_graph *g = build(rate, 2, &st, 1);
        double sig[2] = {0.5, 0.1};
        run(g, 2, 0, settle, dcSignal, rate, sig);
        for (uint32_t lane = 0; lane < 2; lane++) {
            n60_status s;
            n60_dynamics_readback r = readDyn(g, 10, lane, &s);
            CHECK(s == N60_STATUS_OK && r.kind == N60_STAGE_COMPRESSOR, "linked read lane %u status %d", lane, s);
            CHECK(fabs(r.grNowDb - expected) < 0.05, "%.0f linked lane %u grNow %.4f expected %.4f", rate, lane, r.grNowDb, expected);
            CHECK(r.grMaxDb >= r.grNowDb - 1e-4 && r.grMaxDb < expected + 0.05, "%.0f linked grMax %.4f", rate, r.grMaxDb);
            CHECK(r.inTruePeak == 0 && r.outTruePeak == 0 && r.guardActive == 0, "dynamics stage has no true peak");
        }
        /* The read reset grMax; with no further rendering it reads 0 while grNow stays. */
        n60_dynamics_readback r = readDyn(g, 10, 0, NULL);
        CHECK(r.grMaxDb == 0.0f && fabs(r.grNowDb - expected) < 0.05, "%.0f reset on read: grMax %.4f grNow %.4f", rate, r.grMaxDb, r.grNowDb);
        /* Render one block more: grMax is back (the reduction is held). */
        run(g, 2, settle, BLOCK, dcSignal, rate, sig);
        r = readDyn(g, 10, 1, NULL);
        CHECK(fabs(r.grMaxDb - expected) < 0.05, "%.0f grMax after another block %.4f", rate, r.grMaxDb);
        n60_graph_retire(g);
    }
    {
        n60_stage_desc st = stage(N60_STAGE_COMPRESSOR, 10, 0, 3, unlinked, 10);
        n60_graph *g = build(rate, 2, &st, 1);
        double sig[2] = {0.5, 0.05}; /* lane 1 is -26 dBFS: under the threshold */
        run(g, 2, 0, settle, dcSignal, rate, sig);
        n60_dynamics_readback r0 = readDyn(g, 10, 0, NULL), r1 = readDyn(g, 10, 1, NULL);
        CHECK(fabs(r0.grNowDb - expected) < 0.05, "%.0f unlinked lane 0 %.4f", rate, r0.grNowDb);
        CHECK(r1.grNowDb == 0.0f && r1.grMaxDb == 0.0f, "%.0f unlinked lane 1 under threshold %.4f", rate, r1.grNowDb);
        n60_graph_retire(g);
    }
    {
        /* CORE_DYNAMICS runs the compressor rules and reads like a compressor. */
        n60_stage_desc st = stage(N60_STAGE_CORE_DYNAMICS, 11, 0, 1, linked, 10);
        n60_graph *g = build(rate, 1, &st, 1);
        double sig[1] = {0.5};
        run(g, 1, 0, settle, dcSignal, rate, sig);
        n60_status s;
        n60_dynamics_readback r = readDyn(g, 11, 0, &s);
        CHECK(s == N60_STATUS_OK && fabs(r.grNowDb - expected) < 0.05, "%.0f core dynamics status %d grNow %.4f", rate, s, r.grNowDb);
        n60_graph_retire(g);
    }
}

static void testExpander(double rate) {
    /* threshold -40 dB, ratio 2, range -60 dB, attack 1 ms, release 50 ms, linked */
    const float p[6] = {-40, 2, -60, 1, 50, 1};
    n60_stage_desc st = stage(N60_STAGE_EXPANDER, 12, 0, 3, p, 6);
    n60_graph *g = build(rate, 2, &st, 1);
    /* DC 0.001 is -60 dBFS: (ratio - 1) * (-60 + 40) = -20 dB of gain, above the -60 dB range floor. */
    double sig[2] = {0.001, 0.0005};
    run(g, 2, 0, (uint64_t)(rate * 0.4), dcSignal, rate, sig);
    for (uint32_t lane = 0; lane < 2; lane++) {
        n60_status s;
        n60_dynamics_readback r = readDyn(g, 12, lane, &s);
        CHECK(s == N60_STATUS_OK && r.kind == N60_STAGE_EXPANDER, "expander status %d", s);
        CHECK(fabs(r.grNowDb - 20.0) < 0.1, "%.0f expander lane %u attenuation %.4f expected 20", rate, lane, r.grNowDb);
    }
    n60_graph_retire(g);
}

static void testProtection(double rate) {
    /* limiter on, ceiling -6 dB, attack 1 ms, release 50 ms, look-ahead 10 ms, true-peak guard, factor 4 */
    const float guard[7] = {1, -6, 1, 50, 10, 1, 4};
    const float plain[7] = {1, -6, 1, 50, 10, 0, 1};
    const double ceilLin = pow(10.0, -6.0 / 20.0);
    const uint64_t settle = (uint64_t)(rate * 0.3);
    {
        n60_stage_desc st = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, guard, 7);
        n60_graph *g = build(rate, 2, &st, 1);
        double sig[2] = {0.9, 0.45};
        run(g, 2, 0, settle, isp, rate, sig);
        (void)readDyn(g, 20, 0, NULL); /* discard the attack transient */
        (void)readDyn(g, 20, 1, NULL);
        run(g, 2, settle, (uint64_t)(rate * 0.05), isp, rate, sig);
        n60_status s;
        n60_dynamics_readback r0 = readDyn(g, 20, 0, &s), r1 = readDyn(g, 20, 1, NULL);
        CHECK(s == N60_STATUS_OK && r0.kind == N60_STAGE_PROTECTION, "protection read status %d", s);
        CHECK(r0.guardActive == 1, "%.0f guard active", rate);
        /* The inter-sample peak: 0.9 true against 0.636 at the samples. */
        CHECK(fabs(r0.inTruePeak - 0.9) < 0.02, "%.0f lane 0 input true peak %.4f expected 0.9", rate, r0.inTruePeak);
        CHECK(r0.inTruePeak > 0.636 + 0.1, "%.0f true peak above the sample peak: %.4f", rate, r0.inTruePeak);
        CHECK(fabs(r1.inTruePeak - 0.45) < 0.012, "%.0f lane 1 input true peak %.4f expected 0.45", rate, r1.inTruePeak);
        CHECK(r0.outTruePeak <= ceilLin * 1.001, "%.0f output true peak %.4f over the ceiling %.4f", rate, r0.outTruePeak, ceilLin);
        CHECK(r0.outTruePeak > ceilLin * 0.9, "%.0f output true peak %.4f unexpectedly low", rate, r0.outTruePeak);
        const double expectedGr = db(0.9 / ceilLin);
        CHECK(fabs(r0.grNowDb - expectedGr) < 0.3, "%.0f limiter reduction %.4f expected %.4f", rate, r0.grNowDb, expectedGr);
        CHECK(r0.grMaxDb >= r0.grNowDb - 1e-3 && fabs(r1.grMaxDb - r0.grMaxDb) < 1e-6 && fabs(r1.grNowDb - r0.grNowDb) < 1e-6,
              "%.0f reduction is linked across lanes: %.4f/%.4f vs %.4f/%.4f", rate, r0.grMaxDb, r0.grNowDb, r1.grMaxDb, r1.grNowDb);
        r0 = readDyn(g, 20, 0, NULL);
        CHECK(r0.grMaxDb == 0.0f && r0.inTruePeak == 0.0f && r0.outTruePeak == 0.0f, "%.0f protection reset on read", rate);
        n60_graph_retire(g);
    }
    {
        n60_stage_desc st = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, plain, 7);
        n60_graph *g = build(rate, 2, &st, 1);
        double sig[2] = {0.9, 0.9};
        run(g, 2, 0, (uint64_t)(rate * 0.1), isp, rate, sig);
        n60_dynamics_readback r = readDyn(g, 20, 0, NULL);
        CHECK(r.guardActive == 0, "%.0f no guard without oversampling", rate);
        CHECK(fabs(r.inTruePeak - 0.9 * 0.70710678) < 1e-3, "%.0f sample peak %.4f expected 0.636", rate, r.inTruePeak);
        n60_graph_retire(g);
    }
    {
        /* Limiter off: protection is a bypass; nothing is measured and nothing is reduced. */
        const float off[7] = {0, -6, 1, 50, 10, 0, 1};
        n60_stage_desc st = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, off, 7);
        n60_graph *g = build(rate, 2, &st, 1);
        double sig[2] = {0.9, 0.9};
        run(g, 2, 0, (uint64_t)(rate * 0.05), isp, rate, sig);
        n60_dynamics_readback r = readDyn(g, 20, 0, NULL);
        CHECK(r.grMaxDb == 0.0f && r.grNowDb == 0.0f && r.guardActive == 0, "%.0f bypassed protection reads zero", rate);
        n60_graph_retire(g);
    }
    {
        /* E6 S12f2 (G35): oversampling only (limiter and clipper off). The half-band round trip is the whole latency
         * (32 frames at 2x, 48 at 4x), hard-asserted rather than compared with the kernel; the limiter guard is not
         * active, and a limiter at the same factor adds its look-ahead and reports the guard. */
        const uint32_t factors[2] = {2, 4};
        const uint32_t expectLat[2] = {32, 48};
        for (int k = 0; k < 2; k++) {
            const float only[7] = {0, -6, 1, 50, 10, 0, (float)factors[k]};
            n60_stage_desc st = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, only, 7);
            n60_graph *g = build(rate, 2, &st, 1);
            double sig[2] = {0.5, 0.5};
            run(g, 2, 0, (uint64_t)(rate * 0.05), isp, rate, sig);
            n60_dynamics_readback r = readDyn(g, 20, 0, NULL);
            CHECK(n60_graph_latency_frames(g) == expectLat[k], "%.0f oversampling-only %ux latency %u expected %u", rate,
                  factors[k], n60_graph_latency_frames(g), expectLat[k]);
            CHECK(r.guardActive == 0 && r.grMaxDb == 0.0f && r.grNowDb == 0.0f, "%.0f oversampling-only %ux guard %u", rate,
                  factors[k], r.guardActive);
            n60_graph_retire(g);

            const float lim[7] = {1, -6, 1, 50, 10, 0, (float)factors[k]};
            n60_stage_desc st2 = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, lim, 7);
            n60_graph *g2 = build(rate, 2, &st2, 1);
            run(g2, 2, 0, (uint64_t)(rate * 0.05), isp, rate, sig);
            r = readDyn(g2, 20, 0, NULL);
            const uint32_t la = (uint32_t)ceil(10.0 * 0.001 * rate * factors[k]);
            const uint32_t want = expectLat[k] + (la + factors[k] - 1) / factors[k];
            CHECK(n60_graph_latency_frames(g2) == want, "%.0f limiter %ux latency %u expected %u", rate, factors[k],
                  n60_graph_latency_frames(g2), want);
            CHECK(r.guardActive == 1, "%.0f limiter %ux guard active", rate, factors[k]);
            n60_graph_retire(g2);
        }
    }
}

/* Publishes `st` as the graph's new topology (same rate and channels as `build`). */
static void republish(n60_graph *g, double rate, uint32_t ch, const n60_stage_desc *st, uint32_t n) {
    n60_graph_desc d;
    memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = BLOCK;
    d.inputChannels = d.outputChannels = ch;
    d.stages = st;
    d.stageCount = n;
    CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish at %.0f", rate);
}

/* E38 S46 (ABI v68): the gain rider's attenuation, the sustained limiter reduction and the limiter input peak without the
 * rider. A steady tone into the limiter needs a fixed total reduction, so at any moment rider + limiter must add up to it. */
static void testRider(double rate) {
    const float on[18] = {1, -6, 1, 50, 5, 1, 2, 0, 6, 0, 0.5f, 2, 0, 1, 1, 1, 6, 0};
    float off[18], bypass[18];
    memcpy(off, on, sizeof off);
    off[14] = 0;
    memcpy(bypass, off, sizeof bypass);
    bypass[0] = 0; bypass[5] = 0; bypass[6] = 1;
    double sig[2] = {0.9, 0.45};
    const double need = db(0.9) + 6.0;
    n60_stage_desc st = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, off, 18);
    uint64_t pos = 0;
    const uint64_t second = (uint64_t)rate;
    {
        /* Rider off: nothing is taken, both input peaks agree, and the 1 s follower has covered 1 - 1/e after one second. */
        n60_graph *g = build(rate, 2, &st, 1);
        run(g, 2, 0, second, isp, rate, sig);
        n60_dynamics_readback r = readDyn(g, 20, 0, NULL);
        CHECK(r.riderNowDb == 0.0f && r.riderMaxDb == 0.0f, "%.0f rider off reads %.4f/%.4f", rate, r.riderNowDb, r.riderMaxDb);
        CHECK(r.inTruePeakPreRider == r.inTruePeak && r.inTruePeak > 0.8f, "%.0f rider off peaks %.5f vs %.5f", rate, r.inTruePeakPreRider, r.inTruePeak);
        CHECK(fabs(r.sustainedNowDb - need * (1.0 - exp(-1.0))) < 0.1, "%.0f sustained %.4f expected %.4f", rate, r.sustainedNowDb, need * (1.0 - exp(-1.0)));
        n60_graph_retire(g);
    }
    {
        /* The same on a stage without the v12 parameters, and with the limiter idle. */
        st.paramCount = 7;
        n60_graph *g = build(rate, 2, &st, 1);
        run(g, 2, 0, second, isp, rate, sig);
        n60_dynamics_readback r = readDyn(g, 20, 0, NULL);
        CHECK(r.sustainedPreRiderDb == r.sustainedNowDb, "%.0f no rider, sustained %.4f vs %.4f", rate, r.sustainedPreRiderDb, r.sustainedNowDb);
        CHECK(fabs(r.sustainedNowDb - need * (1.0 - exp(-1.0))) < 0.1, "%.0f plain limiter sustained %.4f", rate, r.sustainedNowDb);
        const double quiet[2] = {0.1, 0.1};
        run(g, 2, second, second, isp, rate, quiet);
        const float after = readDyn(g, 20, 0, NULL).sustainedNowDb;
        CHECK(after < r.sustainedNowDb * 0.5f && after > r.sustainedNowDb * 0.3f, "%.0f sustained falls to %.4f", rate, after);
        n60_graph_retire(g);
        st.paramCount = 18;
    }
    st.params = on;
    n60_graph *g = build(rate, 2, &st, 1);
    run(g, 2, pos, 3 * second, isp, rate, sig);
    pos += 3 * second;
    n60_dynamics_readback r0 = readDyn(g, 20, 0, NULL), r1 = readDyn(g, 20, 1, NULL);
    CHECK(r0.riderNowDb > 0.5f && fabs(r0.riderNowDb + r0.grNowDb - need) < 0.05, "%.0f rider %.4f + limiter %.4f expected %.4f", rate, r0.riderNowDb, r0.grNowDb, need);
    CHECK(r0.riderMaxDb >= r0.riderNowDb && r0.riderMaxDb < need, "%.0f rider max %.4f now %.4f", rate, r0.riderMaxDb, r0.riderNowDb);
    CHECK(r1.riderNowDb == r0.riderNowDb && r1.riderMaxDb == r0.riderMaxDb && r1.sustainedNowDb == r0.sustainedNowDb, "%.0f reading one lane took the other's rider values", rate);
    /* Without the rider the limiter would hold the whole reduction: what is left of it plus what the rider took. */
    CHECK(r0.sustainedPreRiderDb > r0.sustainedNowDb + 0.5f && fabs(r0.sustainedPreRiderDb - need) < 0.4, "%.0f sustained ahead of the rider %.4f expected %.4f", rate, r0.sustainedPreRiderDb, need);
    /* After the reset only the ridden signal is seen: the plain peak has dropped by the rider, the other one has not. The rider
     * still grows, so the drop lies between what it held at the start of this stretch and its largest value. */
    const float atStart = r0.riderNowDb;
    run(g, 2, pos, second / 10, isp, rate, sig);
    pos += second / 10;
    r0 = readDyn(g, 20, 0, NULL);
    r1 = readDyn(g, 20, 1, NULL);
    CHECK(fabs(db(r0.inTruePeakPreRider / 0.9)) < 0.06 && fabs(db(r1.inTruePeakPreRider / 0.45)) < 0.06, "%.0f peaks ahead of the rider %.4f %.4f", rate, r0.inTruePeakPreRider, r1.inTruePeakPreRider);
    const double drop = db(0.9 / r0.inTruePeak);
    CHECK(drop > atStart - 0.02 && drop < r0.riderMaxDb + 0.02, "%.0f the rider lowered the peak by %.4f, reported %.4f to %.4f", rate, drop, atStart, r0.riderMaxDb);
    r0 = readDyn(g, 20, 0, NULL);
    CHECK(r0.riderMaxDb == 0.0f && r0.inTruePeakPreRider == 0.0f && r0.riderNowDb > 0.5f && r0.sustainedNowDb > 0.5f, "%.0f what a read resets", rate);

    /* Callers built against v65 and v66 still read, and nothing past their struct is written. */
    const size_t sizes[2] = {offsetof(n60_dynamics_readback, boostNowDb), offsetof(n60_dynamics_readback, riderNowDb)};
    for (int k = 0; k < 2; k++) {
        n60_dynamics_readback old;
        memset(&old, 0x5a, sizeof old);
        const n60_dynamics_readback untouched = old;
        old.structSize = (uint32_t)sizes[k];
        CHECK(n60_graph_read_dynamics(g, 20, 0, &old) == N60_STATUS_OK && old.kind == N60_STAGE_PROTECTION && old.grNowDb > 0.5f && old.structSize == sizes[k], "%.0f struct size %zu", rate, sizes[k]);
        CHECK(memcmp((const char *)&old + sizes[k], (const char *)&untouched + sizes[k], sizeof old - sizes[k]) == 0, "%.0f wrote past a %zu byte struct", rate, sizes[k]);
    }

    /* Switched off, the rider lets go over its own time: what it still holds is still reported. */
    const float held = r0.riderNowDb;
    st.params = off;
    republish(g, rate, 2, &st, 1);
    run(g, 2, pos, second / 10, isp, rate, sig);
    pos += second / 10;
    (void)readDyn(g, 20, 0, NULL); /* the oversampling filter starts empty in a new graph: its onset overshoots a little */
    run(g, 2, pos, second / 2, isp, rate, sig);
    pos += second / 2;
    r0 = readDyn(g, 20, 0, NULL);
    CHECK(r0.riderNowDb > 0.1f && r0.riderNowDb < held && r0.riderMaxDb >= r0.riderNowDb, "%.0f rider letting go %.4f from %.4f", rate, r0.riderNowDb, held);
    CHECK(fabs(db(r0.inTruePeakPreRider / 0.9)) < 0.06, "%.0f peak while letting go %.4f", rate, r0.inTruePeakPreRider);

    /* Without the rider and clipper parameters (what the app publishes when both are off) nothing is held any more, and the
     * sustained reduction is still followed: it goes on from where it was and settles on the whole reduction. */
    st.params = off;
    st.paramCount = 7;
    const float sustainedBefore = r0.sustainedNowDb;
    republish(g, rate, 2, &st, 1);
    run(g, 2, pos, second / 20, isp, rate, sig);
    pos += second / 20;
    (void)readDyn(g, 20, 0, NULL); /* the old graph's last fade is in this one (E38 S49) */
    run(g, 2, pos, second / 20, isp, rate, sig);
    pos += second / 20;
    r0 = readDyn(g, 20, 0, NULL);
    CHECK(r0.riderNowDb == 0.0f && r0.riderMaxDb == 0.0f && r0.inTruePeakPreRider == r0.inTruePeak, "%.0f plain limiter reads a rider %.4f", rate, r0.riderNowDb);
    CHECK(r0.sustainedNowDb > sustainedBefore - 0.05 && r0.sustainedNowDb < need, "%.0f sustained %.4f after %.4f", rate, r0.sustainedNowDb, sustainedBefore);
    st.paramCount = 18;

    {
        /* The rider still holds a part of it after a quiet stretch that needs none: that does not count. */
        st.params = on;
        n60_graph *q = build(rate, 2, &st, 1);
        run(q, 2, 0, 3 * second, isp, rate, sig);
        const double quiet[2] = {0.05, 0.05};
        run(q, 2, 3 * second, 4 * second, isp, rate, quiet);
        const n60_dynamics_readback r = readDyn(q, 20, 0, NULL);
        CHECK(r.riderNowDb > 0.2f && r.sustainedPreRiderDb < 0.12f && r.sustainedPreRiderDb >= r.sustainedNowDb, "%.0f idle rider holds %.4f, counted %.4f", rate, r.riderNowDb, r.sustainedPreRiderDb);
        n60_graph_retire(q);
    }
    st.params = bypass;
    republish(g, rate, 2, &st, 1);
    run(g, 2, pos, second / 10, isp, rate, sig);
    (void)readDyn(g, 20, 0, NULL);
    r0 = readDyn(g, 20, 0, NULL);
    CHECK(r0.riderNowDb == 0.0f && r0.sustainedNowDb == 0.0f && r0.sustainedPreRiderDb == 0.0f && r0.riderMaxDb == 0.0f && r0.inTruePeakPreRider == 0.0f, "%.0f bypass reads %.4f %.4f", rate, r0.riderNowDb, r0.sustainedNowDb);
    n60_graph_retire(g);

    /* The other kinds have no rider. */
    const float expander[6] = {-50, 2, -40, 2, 50, 1};
    st = stage(N60_STAGE_EXPANDER, 20, 0, 0, expander, 6);
    g = build(rate, 2, &st, 1);
    run(g, 2, 0, second / 10, isp, rate, sig);
    r0 = readDyn(g, 20, 0, NULL);
    CHECK(r0.riderNowDb == 0.0f && r0.riderMaxDb == 0.0f && r0.sustainedNowDb == 0.0f && r0.inTruePeakPreRider == 0.0f && r0.sustainedPreRiderDb == 0.0f, "%.0f expander has no rider values", rate);
    n60_graph_retire(g);
}

/* S8c follow-up: the limiter is switched off, then on again, while the graph is rendering. The limiter
 * flag is not a live parameter (only 1..3 are), so the switch is a topology publish; the readbacks must
 * follow it: a bypassed limiter reads zero reduction and no guard, passes the signal through unchanged,
 * and reading again after the switch back shows the limiter working. */
static void testLimiterBypassedDuringPlayback(double rate) {
    const float on[7] = {1, -6, 1, 50, 10, 1, 4};
    /* Factor 1: with the limiter off, a factor above 1 is an oversampling round trip (ABI v27), not a bypass. */
    const float off[7] = {0, -6, 1, 50, 10, 1, 1};
    const double ceilLin = pow(10.0, -6.0 / 20.0);
    n60_stage_desc stOn = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, on, 7);
    n60_stage_desc stOff = stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, off, 7);
    n60_graph *g = build(rate, 2, &stOn, 1);
    double sig[2] = {0.9, 0.9};
    uint64_t pos = 0;
    const uint64_t settle = (uint64_t)(rate * 0.3);
    run(g, 2, pos, settle, isp, rate, sig);
    pos += settle;
    n60_dynamics_readback r = readDyn(g, 20, 0, NULL);
    CHECK(r.guardActive == 1 && r.grNowDb > 1.0 && r.grMaxDb > 1.0, "%.0f limiter working before bypass: gr %.3f guard %u", rate, r.grNowDb, r.guardActive);

    /* A live parameter post cannot flip the limiter flag. */
    n60_param_record rec = {20, 0, 0.0f, 0};
    CHECK(n60_graph_post_params(g, &rec, 1) == N60_STATUS_UNSUPPORTED, "limiter flag is not a live parameter");

    /* Bypass during playback. Drain the switch (the fade of the old graph included, E38 S49), then measure. */
    republish(g, rate, 2, &stOff, 1);
    run(g, 2, pos, (uint64_t)(rate * 0.1), isp, rate, sig);
    pos += (uint64_t)(rate * 0.1);
    (void)readDyn(g, 20, 0, NULL);
    (void)readDyn(g, 20, 1, NULL);
    (void)n60_graph_collect(g);
    run(g, 2, pos, (uint64_t)(rate * 0.1), isp, rate, sig);
    pos += (uint64_t)(rate * 0.1);
    for (uint32_t lane = 0; lane < 2; lane++) {
        n60_status s;
        r = readDyn(g, 20, lane, &s);
        CHECK(s == N60_STATUS_OK && r.kind == N60_STAGE_PROTECTION, "bypassed read status %d", s);
        CHECK(r.grNowDb == 0.0f && r.grMaxDb == 0.0f && r.guardActive == 0 && r.inTruePeak == 0.0f && r.outTruePeak == 0.0f,
              "%.0f bypassed lane %u reads zero: gr %.3f/%.3f guard %u in %.3f out %.3f", rate, lane,
              r.grNowDb, r.grMaxDb, r.guardActive, r.inTruePeak, r.outTruePeak);
    }
    /* The bypassed stage passes the signal through unchanged and adds no latency. */
    {
        static float in[2][BLOCK], out[2][BLOCK];
        const float *ip[2] = {in[0], in[1]};
        float *op[2] = {out[0], out[1]};
        for (uint32_t i = 0; i < BLOCK; i++) in[0][i] = in[1][i] = isp(0, pos + i, rate, sig);
        CHECK(n60_graph_process(g, ip, op, BLOCK) == N60_STATUS_OK, "process bypassed");
        int same = 1;
        for (uint32_t i = 0; i < BLOCK; i++) same &= out[0][i] == in[0][i] && out[1][i] == in[1][i];
        CHECK(same, "%.0f bypassed limiter is bit-exact", rate);
        pos += BLOCK;
    }

    /* Back on during playback: the limiter and the guard report again, within the ceiling. */
    republish(g, rate, 2, &stOn, 1);
    run(g, 2, pos, settle, isp, rate, sig);
    pos += settle;
    (void)readDyn(g, 20, 0, NULL);
    run(g, 2, pos, (uint64_t)(rate * 0.05), isp, rate, sig);
    r = readDyn(g, 20, 0, NULL);
    CHECK(r.guardActive == 1 && r.grNowDb > 1.0 && r.outTruePeak <= ceilLin * 1.001,
          "%.0f limiter back on: gr %.3f guard %u out %.4f", rate, r.grNowDb, r.guardActive, r.outTruePeak);
    n60_graph_retire(g);
}

static void testOverRange(double rate) {
    n60_stage_desc st[3];
    st[0] = stage(N60_STAGE_METER_IN, 2, N60_LANE_ALL, 0, NULL, 0);
    st[1] = stage(N60_STAGE_METER_OUT, 7, N60_LANE_ALL, 0, NULL, 0);
    st[2] = stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, 0, (const float[]){0.5f}, 1);
    /* Order is fixed by the kind positions: METER_IN, GAIN, METER_OUT. */
    n60_stage_desc ordered[3] = {st[0], st[2], st[1]};
    n60_graph *g = build(rate, 2, ordered, 3);
    double sig[2] = {0, 0};
    run(g, 2, 0, 4096, burst, rate, sig);
    uint64_t in0 = 0, in1 = 0, out0 = 7;
    CHECK(n60_graph_read_over_range(g, 2, 0, &in0) == N60_STATUS_OK && in0 == 100, "%.0f input over-range lane 0: %llu", rate, (unsigned long long)in0);
    CHECK(n60_graph_read_over_range(g, 2, 1, &in1) == N60_STATUS_OK && in1 == 100, "%.0f input over-range lane 1: %llu", rate, (unsigned long long)in1);
    /* Halved by the gain stage: 0.75 does not exceed full scale downstream. */
    CHECK(n60_graph_read_over_range(g, 7, 0, &out0) == N60_STATUS_OK && out0 == 0, "%.0f output over-range after -6 dB: %llu", rate, (unsigned long long)out0);
    CHECK(n60_graph_read_over_range(g, 2, 0, &in0) == N60_STATUS_OK && in0 == 0, "%.0f over-range reset on read: %llu", rate, (unsigned long long)in0);
    run(g, 2, 0, 2048, burst, rate, sig);
    CHECK(n60_graph_read_over_range(g, 2, 0, &in0) == N60_STATUS_OK && in0 == 100, "%.0f accumulates across blocks: %llu", rate, (unsigned long long)in0);
    n60_graph_retire(g);

    /* Without the gain stage the output meter sees the burst too, and the count survives block splits. */
    n60_stage_desc two[2] = {st[0], st[1]};
    g = build(rate, 2, two, 2);
    run(g, 2, 0, 4096, burst, rate, sig);
    uint64_t o = 0;
    CHECK(n60_graph_read_over_range(g, 7, 1, &o) == N60_STATUS_OK && o == 100, "%.0f output over-range %llu", rate, (unsigned long long)o);
    n60_graph_retire(g);
}

static void testArguments(void) {
    const float p[10] = {-20, 4, 0, 1, 50, 0, 0, 0, 0, 1};
    n60_stage_desc st[2] = {stage(N60_STAGE_METER_IN, 2, N60_LANE_ALL, 0, NULL, 0), stage(N60_STAGE_COMPRESSOR, 10, 0, 1, p, 10)};
    n60_graph *g = build(48000, 2, st, 2);
    n60_status s;
    n60_dynamics_readback r;
    memset(&r, 0, sizeof r);
    r.structSize = sizeof r;
    CHECK(n60_graph_read_dynamics(NULL, 10, 0, &r) == N60_STATUS_BAD_ARGUMENT, "null graph");
    CHECK(n60_graph_read_dynamics(g, 10, 0, NULL) == N60_STATUS_BAD_ARGUMENT, "null out");
    r.structSize = 4;
    CHECK(n60_graph_read_dynamics(g, 10, 0, &r) == N60_STATUS_ABI_MISMATCH, "struct size");
    r.structSize = sizeof r;
    s = n60_graph_read_dynamics(g, 2, 0, &r);
    CHECK(s == N60_STATUS_BAD_ARGUMENT, "meter stage is not a dynamics stage: %d", s);
    s = n60_graph_read_dynamics(g, 99, 0, &r);
    CHECK(s == N60_STATUS_BAD_ARGUMENT, "unknown stage: %d", s);
    s = n60_graph_read_dynamics(g, 10, 1, &r);
    CHECK(s == N60_STATUS_BAD_ARGUMENT, "lane outside the stage mask: %d", s);
    s = n60_graph_read_dynamics(g, 10, 0, &r);
    CHECK(s == N60_STATUS_OK && r.grMaxDb == 0.0f && r.grNowDb == 0.0f, "reads zero before rendering: %d", s);
    uint64_t c;
    CHECK(n60_graph_read_over_range(g, 10, 0, &c) == N60_STATUS_BAD_ARGUMENT, "over-range of a compressor");
    CHECK(n60_graph_read_over_range(g, 2, 5, &c) == N60_STATUS_BAD_ARGUMENT, "over-range lane out of range");
    CHECK(n60_graph_read_over_range(g, 2, 0, NULL) == N60_STATUS_BAD_ARGUMENT, "over-range null count");
    CHECK(n60_graph_abi_version() == N60_GRAPH_ABI_VERSION, "graph ABI");
    n60_graph_retire(g);
}

/* E23 T2 (replaces the kernel harness pr35_meter_gating): metering is a stage. A graph built without the meter stages
 * publishes no meter readback (the reads are refused, so a meter that was never asked for cannot show a stale value), and
 * a graph with them publishes the input and output levels of the same signal. */
static float dcQuarter(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)i; (void)rate; (void)arg;
    return lane == 0 ? 0.25f : -0.125f;
}
static void testMeterGating(double rate) {
    float peak = 0.0f, rms = 0.0f;
    n60_graph *off = build(rate, 2, NULL, 0);
    run(off, 2, 0, 4096, dcQuarter, rate, NULL);
    CHECK(n60_graph_read_meter(off, 2, 0, &peak, &rms) != N60_STATUS_OK, "%.0f meter read with metering off is refused", rate);
    CHECK(n60_graph_read_meter(off, 7, 0, &peak, &rms) != N60_STATUS_OK, "%.0f output meter read with metering off is refused", rate);
    n60_graph_retire(off);

    n60_stage_desc st[2] = {stage(N60_STAGE_METER_IN, 2, N60_LANE_ALL, 0, NULL, 0), stage(N60_STAGE_METER_OUT, 7, N60_LANE_ALL, 0, NULL, 0)};
    n60_graph *on = build(rate, 2, st, 2);
    run(on, 2, 0, 4096, dcQuarter, rate, NULL);
    for (uint32_t id = 2; id <= 7; id += 5) {
        for (uint32_t lane = 0; lane < 2; lane++) {
            peak = rms = 0.0f;
            CHECK(n60_graph_read_meter(on, id, lane, &peak, &rms) == N60_STATUS_OK, "%.0f meter %u lane %u read", rate, id, lane);
            const float want = lane == 0 ? 0.25f : 0.125f;
            CHECK(fabsf(peak - want) < 1e-5f && fabsf(rms - want) < 1e-4f, "%.0f meter %u lane %u: peak %.5f rms %.5f", rate, id, lane, peak, rms);
        }
    }
    n60_graph_retire(on);
}

/* ---- ABI v70: denoiser and pause gate ---- */
static float gateSignal(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)lane;
    return (float)(arg[0] * sin(2.0 * M_PI * 500.0 * (double)i / rate));
}
static void testGate(double rate) {
    const float p[5] = {-50, 6, 50, 20, 5};
    n60_stage_desc st = stage(N60_STAGE_PAUSE_GATE, 31, 0, 3, p, 5);
    n60_graph *g = build(rate, 2, &st, 1);
    n60_gate_readback r;
    memset(&r, 0, sizeof r);
    CHECK(n60_graph_read_gate(g, 31, &r) == N60_STATUS_ABI_MISMATCH, "gate struct size");
    r.structSize = sizeof r;
    CHECK(n60_graph_read_gate(g, 31, &r) == N60_STATUS_OK && r.open == 1 && r.gain == 1.0f, "%.0f starts open: %u %.4f", rate, r.open, r.gain);
    const double loud = 0.3, soft = 0.0005;
    const uint64_t second = (uint64_t)rate;
    run(g, 2, 0, second / 4, gateSignal, rate, &loud);
    CHECK(n60_graph_read_gate(g, 31, &r) == N60_STATUS_OK && r.open == 1 && r.gain > 0.999f, "%.0f open: %u %.4f", rate, r.open, r.gain);
    run(g, 2, 0, second / 2, gateSignal, rate, &soft);
    CHECK(n60_graph_read_gate(g, 31, &r) == N60_STATUS_OK && r.open == 0 && r.gain < 0.001f, "%.0f closed: %u %.6f", rate, r.open, r.gain);
    run(g, 2, 0, second / 10, gateSignal, rate, &loud);
    CHECK(n60_graph_read_gate(g, 31, &r) == N60_STATUS_OK && r.open == 1 && r.gain > 0.99f, "%.0f open again: %u %.4f", rate, r.open, r.gain);
    n60_denoiser_readback d;
    d.structSize = sizeof d;
    CHECK(n60_graph_read_denoiser(g, 31, &d) == N60_STATUS_BAD_ARGUMENT, "a gate is not a denoiser");
    CHECK(n60_graph_read_gate(g, 30, &r) == N60_STATUS_BAD_ARGUMENT && n60_graph_read_gate(NULL, 31, &r) == N60_STATUS_BAD_ARGUMENT, "gate arguments");
    n60_graph_retire(g);
}

/* Steady white noise; deterministic by index, so a rerun gives the same samples. */
static float hiss(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)rate;
    uint64_t z = (i + 1) * 0x9E3779B97F4A7C15ull + lane;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    z ^= z >> 31;
    return (float)(arg[0] * ((double)(z >> 11) * (2.0 / 9007199254740992.0) - 1.0));
}
static double levelOut(n60_graph *g, uint32_t frames, double rate, double amplitude) {
    float a[BLOCK], b[BLOCK];
    double sum = 0;
    for (uint32_t pos = 0; pos < frames; pos += BLOCK) {
        for (uint32_t i = 0; i < BLOCK; i++) { a[i] = hiss(0, pos + i, rate, &amplitude); b[i] = hiss(1, pos + i, rate, &amplitude); }
        float *io[2] = {a, b};
        n60_graph_process(g, (const float *const *)io, io, BLOCK);
        for (uint32_t i = 0; i < BLOCK; i++) sum += (double)a[i] * a[i];
    }
    return 10.0 * log10(sum / frames + 1e-30);
}
static n60_denoiser_readback denoiser(n60_graph *g) {
    n60_denoiser_readback r;
    memset(&r, 0, sizeof r);
    r.structSize = sizeof r;
    CHECK(n60_graph_read_denoiser(g, 30, &r) == N60_STATUS_OK, "denoiser read");
    return r;
}
static void testDenoiser(double rate) {
    float p[9] = {1, 0, 0.8f, -40, 0, 20, 20000, 0, 0};
    n60_stage_desc st = stage(N60_STAGE_DENOISER, 30, N60_LANE_ALL, 0, p, 9);
    n60_graph *g = build(rate, 2, &st, 1);
    n60_denoiser_readback r;
    memset(&r, 0, sizeof r);
    CHECK(n60_graph_read_denoiser(g, 30, &r) == N60_STATUS_ABI_MISMATCH, "denoiser struct size");
    r = denoiser(g);
    CHECK(r.fftSize >= 256 && r.hopSize == r.fftSize / 2 && r.latencyFrames == r.fftSize && !r.profileReady && r.estimatedNoiseDbfs == -120.0f &&
          r.meanSuppressionDb == 0.0f && r.maxSuppressionDb == 0.0f && r.framesProcessed == 0, "%.0f fresh denoiser", rate);
    const double amp = 0.01;                                   /* uniform: RMS 0.01 / sqrt(3), about -44.8 dBFS in all */
    const uint32_t second = ((uint32_t)rate / BLOCK) * BLOCK;
    levelOut(g, second / 2, rate, amp);
    r = denoiser(g);
    CHECK(!r.profileReady && r.framesProcessed > 0 && r.maxSuppressionDb == 0.0f, "%.0f still learning", rate);
    /* Capture: progress rises to 1 and the profile is there. */
    n60_param_record cmd[2] = {{30, 7, 1.0f, 0}, {30, 8, 1.0f, 0}};
    CHECK(n60_graph_post_params(g, cmd, 2) == N60_STATUS_OK, "capture");
    levelOut(g, second / 2, rate, amp);
    r = denoiser(g);
    CHECK(r.captureActive && !r.capturedProfile && r.captureProgress > 0.3f && r.captureProgress < 0.7f, "%.0f capture %.3f", rate, r.captureProgress);
    levelOut(g, 2 * second, rate, amp);
    const double out = levelOut(g, second, rate, amp), in = 20.0 * log10(amp / sqrt(3.0));
    r = denoiser(g);
    CHECK(!r.captureActive && r.capturedProfile && r.profileReady && r.captureProgress == 1.0f, "%.0f captured %u %u %.3f", rate, r.capturedProfile, r.profileReady, r.captureProgress);
    CHECK(fabs(r.estimatedNoiseDbfs - in) < 3.0, "%.0f noise estimate %.2f, the noise is %.2f dBFS", rate, r.estimatedNoiseDbfs, in);
    CHECK(in - out > 3.0 && fabs(r.meanSuppressionDb - (in - out)) < 2.0 && r.maxSuppressionDb >= r.meanSuppressionDb,
          "%.0f mean %.2f max %.2f dB, the output is %.2f dB down", rate, r.meanSuppressionDb, r.maxSuppressionDb, in - out);
    /* A rebuild with the same FFT size goes on from the readings of the graph it replaces. */
    const uint32_t frames = r.framesProcessed;
    p[2] = 0.7f; p[7] = 1; p[8] = 1;
    n60_graph_desc d;
    memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = BLOCK;
    d.inputChannels = d.outputChannels = 2;
    d.stages = &st;
    d.stageCount = 1;
    CHECK(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish");
    levelOut(g, BLOCK, rate, amp);
    r = denoiser(g);
    CHECK(r.profileReady && r.capturedProfile && r.meanSuppressionDb > 3.0f && r.estimatedNoiseDbfs > -60.0f && r.framesProcessed >= frames, "%.0f after a rebuild %u %.2f %.2f", rate, r.profileReady, r.meanSuppressionDb, r.estimatedNoiseDbfs);
    /* Shed: nothing is taken any more; the profile stays. */
    levelOut(g, second, rate, amp);
    n60_param_record shed = {30, N60_PARAM_SHED, 1.0f, 0};
    CHECK(n60_graph_post_params(g, &shed, 1) == N60_STATUS_OK, "shed");
    levelOut(g, second, rate, amp);
    r = denoiser(g);
    CHECK(r.profileReady && r.meanSuppressionDb == 0.0f && r.maxSuppressionDb == 0.0f, "%.0f shed: %.2f", rate, r.meanSuppressionDb);
    shed.value = 0.0f;
    CHECK(n60_graph_post_params(g, &shed, 1) == N60_STATUS_OK, "restore");
    levelOut(g, second, rate, amp);
    r = denoiser(g);
    CHECK(r.profileReady && r.meanSuppressionDb > 3.0f, "%.0f restored: %.2f", rate, r.meanSuppressionDb);
    /* Reset: gone at once. */
    cmd[0].value = 2.0f;
    cmd[1].value = 2.0f;
    CHECK(n60_graph_post_params(g, cmd, 2) == N60_STATUS_OK, "reset");
    levelOut(g, BLOCK, rate, amp);
    r = denoiser(g);
    CHECK(!r.profileReady && !r.capturedProfile && r.captureProgress == 0.0f && r.estimatedNoiseDbfs == -120.0f, "%.0f reset", rate);
    n60_graph_retire(g);
}

/* E38 S49 (G192): what the outgoing graph plays from the publish to the end of its fade reaches the next read, once.
 * A lane reads 1.5 over 100 samples at a chosen moment; everything else is 0.25. */
static uint64_t gBurstAt, gSecondAt = UINT64_MAX;
static float lateBurst(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)lane; (void)rate; (void)arg;
    return (i >= gBurstAt && i < gBurstAt + 100) ? 1.5f : 0.25f;
}
static float quietly(uint32_t lane, uint64_t i, double rate, const double *arg) {
    (void)lane; (void)i; (void)rate; (void)arg;
    return 0.25f;
}
typedef struct { float inPeak, outPeak, tpIn; uint64_t overs; uint32_t clamps; } Unread;
static Unread unread(n60_graph *g) {
    Unread u;
    float rms = 0;
    memset(&u, 0, sizeof u);
    CHECK(n60_graph_read_meter(g, 2, 1, &u.inPeak, &rms) == N60_STATUS_OK, "read input meter");
    CHECK(n60_graph_read_meter(g, 31, 1, &u.outPeak, &rms) == N60_STATUS_OK, "read final meter");
    CHECK(n60_graph_read_over_range(g, 2, 1, &u.overs) == N60_STATUS_OK, "read overs");
    n60_dynamics_readback r = readDyn(g, 20, 1, NULL);
    u.tpIn = r.inTruePeak;
    u.clamps = r.reserved;
    return u;
}
static void testReadingsAcrossARebuild(double rate) {
    /* An attack slower than the look-ahead: the safety clamp holds the ceiling, and counts. */
    const float on[7] = {1, -1, 20, 50, 1, 0, 1};
    const float gainA = 1.0f, gainB = 1.0f, low = 0.5f;
    n60_stage_desc st[5] = {
        stage(N60_STAGE_METER_IN, 2, N60_LANE_ALL, 0, NULL, 0), stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, 0, &gainA, 1),
        stage(N60_STAGE_GAIN, 4, N60_LANE_ALL, 0, &gainB, 1), stage(N60_STAGE_PROTECTION, 20, N60_LANE_ALL, 0, on, 7),
        stage(N60_STAGE_FINAL_METER, 31, N60_LANE_ALL, 0, NULL, 0)};
    /* The same graph without stage 4: a rebuild that sounds the same. */
    n60_stage_desc other[4] = {st[0], st[1], st[3], st[4]};
    /* And one 6 dB lower: neither its hard limit nor its output meter sees the burst. */
    n60_stage_desc lower[4] = {st[0], stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, 0, &low, 1), st[3], st[4]};
    uint32_t expectedClamps = 0;
    float expectedOut = 0;
    {
        n60_graph *g = build(rate, 2, st, 5);
        gBurstAt = BLOCK + 10;
        run(g, 2, 0, 16 * BLOCK, lateBurst, rate, NULL);
        Unread u = unread(g);
        expectedClamps = u.clamps;
        expectedOut = u.outPeak;
        CHECK(u.overs == 100 && u.inPeak == 1.5f, "%.0f reference reads %llu, %.3f", rate, (unsigned long long)u.overs, u.inPeak);
        n60_graph_retire(g);
    }
    /* mode 0: a fade. 1: no fade. 2: a second publish while the first fades. 3: a read between. 4: refused for CPU.
     * 5: the burst before the publish, unread. 6: to a graph 6 dB lower. */
    for (int mode = 0; mode < 7; mode++) {
        n60_graph *g = build(rate, 2, st, 5);
        n60_rebuild_options o;
        memset(&o, 0, sizeof o);
        o.structSize = sizeof o;
        o.fadeMs = mode == 1 ? 0 : 20;
        o.cpuBudgetPercent = mode == 4 ? 1e-6f : 0;
        CHECK(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options");
        uint64_t pos = 0;
        run(g, 2, pos, 64 * BLOCK, quietly, rate, NULL);
        pos += 64 * BLOCK;
        if (mode == 5) {
            gBurstAt = pos + 10;
            run(g, 2, pos, 4 * BLOCK, lateBurst, rate, NULL);
            pos += 4 * BLOCK;
        } else {
            (void)unread(g);
        }
        republish(g, rate, 2, mode == 6 ? lower : other, 4);
        if (mode != 5) gBurstAt = pos + 10; /* the first block after the publish: only the old graph is heard */
        Unread sum;
        memset(&sum, 0, sizeof sum);
        for (int step = 0; step < 4; step++) {
            const uint64_t part = (uint64_t)(rate * 0.12) / BLOCK * BLOCK / (step == 0 ? 24 : 1) / BLOCK * BLOCK + BLOCK;
            run(g, 2, pos, part, lateBurst, rate, NULL);
            pos += part;
            if (step == 0 && mode == 2) republish(g, rate, 2, st, 5);
            if ((step == 0 && mode == 3) || step == 3) {
                Unread u = unread(g);
                sum.inPeak = fmaxf(sum.inPeak, u.inPeak);
                sum.outPeak = fmaxf(sum.outPeak, u.outPeak);
                sum.tpIn = fmaxf(sum.tpIn, u.tpIn);
                sum.overs += u.overs;
                sum.clamps += u.clamps;
            }
            n60_graph_collect(g);
        }
        n60_rebuild_status done;
        memset(&done, 0, sizeof done);
        done.structSize = sizeof done;
        CHECK(n60_graph_get_rebuild_status(g, &done) == N60_STATUS_OK && done.state == 0, "%.0f mode %d still rebuilding", rate, mode);
        CHECK(mode != 4 || done.lastResult == 2, "%.0f not refused: %u", rate, done.lastResult);
        CHECK(sum.inPeak == 1.5f, "%.0f mode %d input peak %.3f", rate, mode, sum.inPeak);
        CHECK(sum.overs == 100, "%.0f mode %d overs %llu", rate, mode, (unsigned long long)sum.overs);
        CHECK(sum.tpIn == 1.5f, "%.0f mode %d true peak %.3f", rate, mode, sum.tpIn);
        CHECK(fabsf(sum.outPeak - expectedOut) < 0.05f, "%.0f mode %d output peak %.3f, not %.3f", rate, mode, sum.outPeak, expectedOut);
        CHECK(sum.clamps == expectedClamps, "%.0f mode %d hard-limit events %u, not %u", rate, mode, sum.clamps, expectedClamps);
        run(g, 2, pos, 8 * BLOCK, quietly, rate, NULL);
        Unread after = unread(g);
        CHECK(after.inPeak == 0.25f && after.overs == 0 && after.clamps == 0 && after.outPeak < 0.3f, "%.0f mode %d read twice: %.3f %llu %u %.3f",
              rate, mode, after.inPeak, (unsigned long long)after.overs, after.clamps, after.outPeak);
        n60_graph_retire(g);
    }
}

/* E38 S50 (G196): a reader that asks in every block while graphs replace one another gets each peak, over and hard-limit event
 * exactly once, wherever in the change the burst plays. */
static uint64_t gNanAt;
static float burstThenNan(uint32_t lane, uint64_t i, double rate, const double *arg) {
    if (i >= gSecondAt && i - gSecondAt < 100) return 1.5f;
    return i == gNanAt && lane == 2 ? NAN : lateBurst(lane, i, rate, arg);
}
static void testReadingsOnceDuringARebuild(double rate) {
    const float on[7] = {1, -1, 20, 50, 1, 0, 1};
    const float unity = 1.0f;
    const n60_stage_desc in = stage(N60_STAGE_METER_IN, 2, N60_LANE_ALL, 0, NULL, 0), clean = stage(N60_STAGE_SANITISE, 5, N60_LANE_ALL, 0, NULL, 0),
                         gain = stage(N60_STAGE_GAIN, 3, N60_LANE_ALL, 0, &unity, 1), prot = stage(N60_STAGE_PROTECTION, 20, 0, 3, on, 7),
                         last = stage(N60_STAGE_FINAL_METER, 31, N60_LANE_ALL, 0, NULL, 0);
    /* All three sound the same. `open` has no sanitiser, so a NaN on lane 2, which the limiter does not cover, cancels it. */
    const n60_stage_desc a[5] = {clean, in, gain, prot, last}, b[4] = {clean, in, prot, last}, open[4] = {in, gain, prot, last};
    /* How the change ends. chain: b, then a again, posted while the first change runs. */
    enum { completes, atOnce, refused, cancelled, chain, kinds };
    /* Blocks from the publish: before it (read only after it), the first ones, and across the warm-up and the 20 ms fade. */
    const int blocks = (int)(rate * 0.2 / BLOCK) + 8;
    int fadeSeen = 0, cancelledInFade = 0;
    for (int kind = 0; kind < kinds; kind++) {
        uint32_t expected = 0;
        for (int at = -1; at < 12; at++) {
            n60_graph *g = build(rate, 3, a, 5);
            n60_rebuild_options o;
            memset(&o, 0, sizeof o);
            o.structSize = sizeof o;
            o.fadeMs = kind == atOnce ? 0 : 20;
            o.cpuBudgetPercent = kind == refused ? 1e-6f : 0;
            CHECK(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options");
            const uint64_t begin = 64 * BLOCK;
            /* at = 0 ... 11: about every 10 ms, from the warm-up through the fade and past it. */
            const uint64_t step = (uint64_t)(rate * 0.01) / BLOCK * BLOCK + 37;
            gNanAt = UINT64_MAX;
            gBurstAt = at < 0 ? begin - BLOCK + 10 : begin + (uint64_t)at * step + 10;
            run(g, 3, 0, begin - BLOCK, burstThenNan, rate, NULL);
            (void)unread(g);
            run(g, 3, begin - BLOCK, BLOCK, burstThenNan, rate, NULL);
            republish(g, rate, 3, kind == cancelled ? open : b, 4);
            /* Cancelled in the warm-up or in the fade: a little after an early burst was read, before a late one. */
            if (kind == cancelled) gNanAt = begin + (uint64_t)(rate * 0.018) > gBurstAt + 100 + BLOCK ? gBurstAt + 100 + BLOCK : begin + (uint64_t)(rate * 0.018);
            uint64_t overs = 0;
            uint32_t clamps = 0;
            int inPeaks = 0, outPeaks = 0, truePeaks = 0;
            n60_rebuild_status s;
            memset(&s, 0, sizeof s);
            s.structSize = sizeof s;
            for (int k = 0; k < blocks; k++) {
                const uint32_t was = s.state;
                run(g, 3, begin + (uint64_t)k * BLOCK, BLOCK, burstThenNan, rate, NULL);
                CHECK(n60_graph_get_rebuild_status(g, &s) == N60_STATUS_OK, "status");
                if (at >= 0 && k == (int)((gBurstAt - begin) / BLOCK)) fadeSeen += s.state == 2;
                cancelledInFade += kind == cancelled && was == 2 && s.state == 0;
                if (kind == chain && k == 3) republish(g, rate, 3, a, 5);
                const Unread u = unread(g);
                overs += u.overs;
                clamps += u.clamps;
                inPeaks += u.inPeak == 1.5f;
                outPeaks += u.outPeak > 0.8f;
                truePeaks += u.tpIn == 1.5f;
                if (k % 7 == 0) n60_graph_collect(g);
            }
            CHECK(s.state == 0, "%.0f kind %d burst %d still rebuilding", rate, kind, at);
            CHECK(kind != refused || s.lastResult == 2, "%.0f burst %d not refused", rate, at);
            CHECK(kind != cancelled || s.lastResult == 3, "%.0f burst %d not cancelled: %u", rate, at, s.lastResult);
            CHECK(kind != completes || s.completed == 1, "%.0f burst %d not completed", rate, at);
            CHECK(kind != chain || s.completed == 2, "%.0f burst %d chain %u", rate, at, (unsigned)s.completed);
            CHECK(overs == 100, "%.0f kind %d burst %d: %llu overs", rate, kind, at, (unsigned long long)overs);
            /* A burst over two blocks gives two block peaks; the reader asks once a block. */
            const int spans = gBurstAt / BLOCK == (gBurstAt + 99) / BLOCK ? 1 : 2;
            CHECK(inPeaks == spans, "%.0f kind %d burst %d: input peak read %d times, played %d", rate, kind, at, inPeaks, spans);
            CHECK(truePeaks >= 1 && truePeaks <= spans + 1, "%.0f kind %d burst %d: true peak read %d times", rate, kind, at, truePeaks);
            CHECK(outPeaks >= 1 && outPeaks <= spans + 1, "%.0f kind %d burst %d: output peak read %d times", rate, kind, at, outPeaks);
            CHECK(clamps > 0, "%.0f kind %d burst %d: no hard-limit event", rate, kind, at);
            if (at == -1) expected = clamps;
            CHECK(clamps <= expected + 1 && clamps + 1 >= expected, "%.0f kind %d burst %d: %u hard-limit events, not %u", rate, kind, at, clamps, expected);
            n60_graph_retire(g);
        }
    }
    CHECK(fadeSeen > 0 && cancelledInFade > 0, "%.0f no burst (%d) or cancel (%d) fell into a fade", rate, fadeSeen, cancelledInFade);
}

typedef struct { uint64_t overs; uint32_t clamps; } Counts;
static Counts unreadCounts(n60_graph *g) {
    Counts u = {0, 0};
    CHECK(n60_graph_read_over_range(g, 31, 2, &u.overs) == N60_STATUS_OK, "read final overs");
    u.clamps = readDyn(g, 20, 0, NULL).reserved;
    return u;
}
/* The same when the new graph has more or less latency than the old one: what the later one plays again is not counted again,
 * also when the change is cancelled in its fade or a second change follows at once (E38 S50, G196). */
static void testCountsOnceWhenTheLatencyChanges(double rate) {
    const float on[7] = {1, -1, 20, 50, 1, 0, 1};
    const uint32_t most = (uint32_t)(rate * 0.012);
    const float late = (float)most;
    n60_stage_desc clean = stage(N60_STAGE_SANITISE, 5, N60_LANE_ALL, 0, NULL, 0), prot = stage(N60_STAGE_PROTECTION, 20, 0, 3, on, 7),
                   delay = stage(N60_STAGE_DELAY, 8, N60_LANE_ALL, 0, &late, 1), last = stage(N60_STAGE_FINAL_METER, 31, N60_LANE_ALL, 0, NULL, 0);
    delay.capacityFrames = most;
    /* The meter and the limiter are behind the delay; the limiter leaves lane 2 alone, whose overs are counted. */
    const n60_stage_desc soon[3] = {clean, prot, last}, later[4] = {clean, delay, prot, last};
    const n60_stage_desc soonOpen[2] = {prot, last}, laterOpen[3] = {delay, prot, last};
    enum { slower, faster, slowerCancelled, fasterCancelled, slowerTwice, kinds };
    const int blocks = (int)(rate * 0.25 / BLOCK) + 8;
    for (int kind = 0; kind < kinds; kind++) {
        const int fromLate = kind == faster || kind == fasterCancelled;
        const int cancels = kind == slowerCancelled || kind == fasterCancelled;
        uint32_t expected = 0;
        for (int at = 0; at < 30; at++) {
            n60_graph *g = fromLate ? build(rate, 3, later, 4) : build(rate, 3, soon, 3);
            n60_rebuild_options o;
            memset(&o, 0, sizeof o);
            o.structSize = sizeof o;
            o.fadeMs = 20;
            CHECK(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options");
            const uint64_t begin = (uint64_t)(rate * 0.1) / BLOCK * BLOCK;
            gBurstAt = begin + (uint64_t)(rate * 0.0025 * at) + 10;
            /* In the fade (after 1,024 frames or the latency), between two bursts: it comes out of the slower graph 12 ms later. */
            const double fadeAt = fmax(1024 / rate, fromLate ? 0.0 : 0.014) + (fromLate ? 0.008 : -0.002);
            gNanAt = cancels ? begin + (uint64_t)(rate * 0.0025 * ceil(fadeAt / 0.0025)) + 5 : UINT64_MAX;
            run(g, 3, 0, begin, burstThenNan, rate, NULL);
            (void)unreadCounts(g);
            n60_rebuild_status s;
            memset(&s, 0, sizeof s);
            s.structSize = sizeof s;
            if (cancels) republish(g, rate, 3, fromLate ? soonOpen : laterOpen, fromLate ? 2 : 3);
            else republish(g, rate, 3, fromLate ? soon : later, fromLate ? 3 : 4);
            uint64_t overs = 0;
            uint32_t clamps = 0;
            int faded = 0;
            for (int k = 0; k < blocks; k++) {
                run(g, 3, begin + (uint64_t)k * BLOCK, BLOCK, burstThenNan, rate, NULL);
                if (kind == slowerTwice && k == 3) republish(g, rate, 3, soon, 3);
                const Counts u = unreadCounts(g);
                overs += u.overs;
                clamps += u.clamps;
                if (k % 7 == 0) n60_graph_collect(g);
                CHECK(n60_graph_get_rebuild_status(g, &s) == N60_STATUS_OK, "status");
                faded |= s.state == 2;
            }
            CHECK(faded, "%.0f kind %d burst %d: no fade", rate, kind, at);
            CHECK(n60_graph_get_rebuild_status(g, &s) == N60_STATUS_OK && s.state == 0 && s.lastResult == (cancels ? 3u : 1u), "%.0f kind %d burst %d: result %u", rate, kind, at, s.lastResult);
            if (at == 0) expected = clamps;
            CHECK(clamps > 0 && clamps <= expected + 1 && clamps + 1 >= expected, "%.0f kind %d burst %d: %u hard-limit events, not %u", rate, kind, at, clamps, expected);
            CHECK(overs == 100, "%.0f kind %d burst %d: %llu overs", rate, kind, at, (unsigned long long)overs);
            n60_graph_retire(g);
        }
    }
}

/* Two bursts in one change-over, several changes, a delay on one lane only and a refusal while the counts still settle:
 * every over-range sample is counted once, and as many hard-limit events as without a change (E38 S50, G196). */
static void testCountsOfTwoBursts(double rate) {
    const float on[7] = {1, -1, 20, 50, 1, 0, 1};
    const uint32_t most = (uint32_t)(rate * 0.03);
    const float ms12 = (float)(uint32_t)(rate * 0.012), ms30 = (float)most;
    n60_stage_desc prot = stage(N60_STAGE_PROTECTION, 20, 0, 3, on, 7), last = stage(N60_STAGE_FINAL_METER, 31, N60_LANE_ALL, 0, NULL, 0),
                   all12 = stage(N60_STAGE_DELAY, 8, N60_LANE_ALL, 0, &ms12, 1), all30 = stage(N60_STAGE_DELAY, 8, N60_LANE_ALL, 0, &ms30, 1),
                   lane0 = stage(N60_STAGE_DELAY, 9, 0, 0, &ms30, 1), lane2 = stage(N60_STAGE_DELAY, 10, 2, 0, &ms12, 1);
    all12.capacityFrames = all30.capacityFrames = lane0.capacityFrames = lane2.capacityFrames = most;
    const n60_stage_desc early[2] = {prot, last}, late[3] = {all12, prot, last}, later[3] = {all30, prot, last},
                         oneLane[3] = {lane0, prot, last}, twoLanes[4] = {lane0, lane2, prot, last};
    typedef struct { const n60_stage_desc *st; uint32_t n; } Plan;
    const Plan E = {early, 2}, L = {late, 3}, R = {later, 3}, O = {oneLane, 3}, T = {twoLanes, 4};
    /* From, to, and what follows as soon as that is done; `refuse`: the last is refused for its cost. */
    const struct { Plan plan[4]; int changes, refuse; } cases[] = {
        {{L, E}, 1, 0}, {{E, L}, 1, 0}, {{E, L, E}, 2, 0}, {{L, E, L}, 2, 0}, {{L, E, L, E}, 3, 0},
        {{O, T}, 1, 0}, {{T, O}, 1, 0}, {{E, R, R}, 2, 1}, {{R, E, E}, 2, 1},
    };
    const int blocks = (int)(rate * 0.3 / BLOCK) + 8;
    const uint64_t begin = (uint64_t)(rate * 0.1) / BLOCK * BLOCK;
    for (int c = 0; c < (int)(sizeof cases / sizeof cases[0]); c++) {
        for (int at = 0; at < 40; at++) {
            uint32_t clamps[2] = {0, 0};
            for (int changing = 0; changing < 2; changing++) {
                n60_graph *g = build(rate, 3, cases[c].plan[0].st, cases[c].plan[0].n);
                n60_rebuild_options o;
                memset(&o, 0, sizeof o);
                o.structSize = sizeof o;
                o.fadeMs = 20;
                CHECK(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options");
                gNanAt = UINT64_MAX;
                gBurstAt = begin + (uint64_t)(rate * 0.003 * at) + 10;
                gSecondAt = gBurstAt + (uint64_t)(rate * (0.004 + 0.005 * (at % 6)));
                run(g, 3, 0, begin, burstThenNan, rate, NULL);
                (void)unreadCounts(g);
                n60_rebuild_status s;
                memset(&s, 0, sizeof s);
                s.structSize = sizeof s;
                int done = 0;
                uint64_t overs = 0;
                for (int k = 0; k < blocks; k++) {
                    CHECK(n60_graph_get_rebuild_status(g, &s) == N60_STATUS_OK, "status");
                    if (changing && s.state == 0 && done < cases[c].changes) {
                        done++;
                        o.cpuBudgetPercent = cases[c].refuse && done == cases[c].changes ? 1e-6f : 0;
                        CHECK(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options");
                        republish(g, rate, 3, cases[c].plan[done].st, cases[c].plan[done].n);
                    }
                    run(g, 3, begin + (uint64_t)k * BLOCK, BLOCK, burstThenNan, rate, NULL);
                    const Counts u = unreadCounts(g);
                    overs += u.overs;
                    clamps[changing] += u.clamps;
                    if (k % 7 == 0) n60_graph_collect(g);
                }
                CHECK(n60_graph_get_rebuild_status(g, &s) == N60_STATUS_OK && s.state == 0, "status");
                CHECK(!changing || (done == cases[c].changes && s.lastResult == (cases[c].refuse ? 2u : 1u)), "%.0f case %d bursts %d: %d changes, result %u", rate, c, at, done, s.lastResult);
                CHECK(overs == 200, "%.0f case %d bursts %d %s: %llu overs", rate, c, at, changing ? "changing" : "still", (unsigned long long)overs);
                n60_graph_retire(g);
            }
            CHECK(clamps[0] > 0 && abs((int)clamps[1] - (int)clamps[0]) <= 2, "%.0f case %d bursts %d: %u hard-limit events, not %u", rate, c, at, clamps[1], clamps[0]);
        }
    }
    gSecondAt = UINT64_MAX;
}

int main(void) {
    for (unsigned i = 0; i < sizeof kRates / sizeof kRates[0]; i++) {
        testCompressor(kRates[i]);
        testExpander(kRates[i]);
        testProtection(kRates[i]);
        testRider(kRates[i]);
        testOverRange(kRates[i]);
        testReadingsAcrossARebuild(kRates[i]);
        testReadingsOnceDuringARebuild(kRates[i]);
        testCountsOnceWhenTheLatencyChanges(kRates[i]);
        testCountsOfTwoBursts(kRates[i]);
        testLimiterBypassedDuringPlayback(kRates[i]);
        testMeterGating(kRates[i]);
        testGate(kRates[i]);
        testDenoiser(kRates[i]);
    }
    testArguments();
    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    puts("n60core readbacks: dynamics, true-peak, over-range, denoiser and gate readbacks OK at 8 rates");
    return 0;
}
