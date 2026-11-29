/* E6 S12a, E23 T2: the core CLEANUP stage (DC offset filter, infrasonic cascade, mains notch, hum detector) at the eight
 * standard rates, for four configurations, against a frozen corpus (e23_corpus_cleanup.inc, see e23_corpus.h). Each case
 * holds the mains detector readback, then the left and right output summaries.
 * A -DN60_E23_WRITE_CORPUS build writes the corpus from the core output, which is a deliberate DSP change. The corpus was
 * first checked against the float kernel (deleted in E23 K2b; see the git history of this file for the comparison). */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "n60/graph.h"
#include "e23_corpus.h"
#ifndef N60_E23_WRITE_CORPUS
#include "e23_corpus_cleanup.inc"
#endif

#define N 400000
static float inL[N], inR[N], cL[N], cR[N];
#define STRIDE (1 + 2 * E23_CH_VALUES)

int main(void) {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    int failures = 0;
#ifdef N60_E23_WRITE_CORPUS
    e23_open("kCorpus");
#endif
    for (unsigned r = 0; r < 8; r++) {
        const double rate = rates[r];
        for (unsigned m = 0; m < 4; m++) {
            unsigned seed = 99;
            const double hum = (m == 3) ? 59.9 : 50.0;
            for (int i = 0; i < N; i++) {
                seed = seed * 1664525u + 1013904223u;
                float noise = 0.02f * ((float)((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
                inL[i] = 0.05f + 0.3f * (float)sin(2.0 * M_PI * 997.0 * i / rate) + 0.1f * (float)sin(2.0 * M_PI * hum * i / rate) +
                         0.1f * (float)sin(2.0 * M_PI * 15.0 * i / rate) + noise;
                inR[i] = -0.03f + 0.2f * (float)sin(2.0 * M_PI * 1500.0 * i / rate) + 0.08f * (float)sin(2.0 * M_PI * hum * i / rate) - noise;
            }
            const int dc = (m == 0 || m == 3), infra = (m == 1 || m == 3), mains = (m == 2 || m == 3), det = (m == 2 || m == 3);
            const int slope = (m == 3) ? 2 : 1;
            const float centre = (m == 3) ? 60.0f : 50.0f;
            const float fund = (m == 3) ? 60.0f : 50.0f;
            const uint32_t count = (m == 3) ? 4 : 6;
            float depths[16];
            for (int k = 0; k < 16; k++) depths[k] = -12.0f - (float)k;

            float p[26] = {(float)dc, (float)infra, 20.0f, (float)slope, (float)mains, fund, (float)count, 20.0f, (float)det, centre};
            for (int k = 0; k < 16; k++) p[10 + k] = depths[k];
            n60_stage_desc st;
            memset(&st, 0, sizeof st);
            st.structSize = sizeof st;
            st.kind = N60_STAGE_CLEANUP;
            st.stageId = 1;
            st.laneA = 0;
            st.laneB = 1;
            st.params = p;
            st.paramCount = 26;
            n60_graph_desc d;
            memset(&d, 0, sizeof d);
            d.structSize = sizeof d;
            d.abiVersion = N60_GRAPH_ABI_VERSION;
            d.sampleRate = rate;
            d.maxBlockFrames = 512;
            d.inputChannels = d.outputChannels = 2;
            d.stages = &st;
            d.stageCount = 1;
            n60_graph *g = NULL;
            if (n60_graph_build(&d, &g) != N60_STATUS_OK) { fprintf(stderr, "core build failed\n"); return 1; }
            for (int off = 0; off < N; off += 512) {
                const float *ip[2] = {inL + off, inR + off};
                float *op[2] = {cL + off, cR + off};
                n60_graph_process(g, ip, op, 512 > N - off ? N - off : 512);
            }
            double moved = 0;
            for (int i = 0; i < N; i++) { double e = fabs((double)cL[i] - inL[i]); if (e > moved) moved = e; }
            if (!(moved > 1e-3)) { fprintf(stderr, "FAIL stage did not change the signal\n"); failures++; }
            n60_mains_readback mr;
            memset(&mr, 0, sizeof mr);
            mr.structSize = sizeof mr;
            if (det) {
                if (n60_graph_read_mains(g, 1, &mr) != N60_STATUS_OK) { fprintf(stderr, "read_mains failed\n"); failures++; }
                if (!(mr.frequencyHz > 40.0f)) { fprintf(stderr, "FAIL detector found nothing\n"); failures++; }
            }
            const int latency = (int)n60_graph_latency_frames(g);
            double rec[STRIDE];
            rec[0] = mr.frequencyHz;
            e23_summarise(cL, N, latency, rec + 1);
            e23_summarise(cR, N, latency, rec + 1 + E23_CH_VALUES);
#ifdef N60_E23_WRITE_CORPUS
            e23_put(rec, STRIDE);
#else
            {
                const double *want = kCorpus + (size_t)(r * 4 + m) * STRIDE;
                char label[64];
                snprintf(label, sizeof label, "rate %.0f mode %u L", rate, m);
                failures += e23_compare(rec + 1, want + 1, label);
                snprintf(label, sizeof label, "rate %.0f mode %u R", rate, m);
                failures += e23_compare(rec + 1 + E23_CH_VALUES, want + 1 + E23_CH_VALUES, label);
                if (det && !(fabs(rec[0] - want[0]) < 0.01)) { fprintf(stderr, "FAIL detector %.4f vs frozen %.4f at %.0f mode %u\n", rec[0], want[0], rate, m); failures++; }
            }
#endif
            n60_graph_retire(g);
        }
    }
#ifdef N60_E23_WRITE_CORPUS
    e23_close();
#endif
    if (failures) return 1;
    puts("n60core parity: CLEANUP matches the frozen corpus");
    return 0;
}
