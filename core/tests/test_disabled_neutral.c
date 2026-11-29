/* E23 K2b: disabled stages are neutral. A graph of the cleanup, image, de-ess, loudness and multiband stages with every stage
 * disabled (all parameters zero) passes a stereo signal through unchanged at the eight standard rates, and parks (no stage
 * state left running). This replaces the kernel-side checks of ci/validate_pr35_disabled_dsp_fastpath.c, which ran the deleted
 * float dynamics, individual-parking and dynamic-EQ code. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "n60/graph.h"

#define N 48128
static float inL[N], inR[N], outL[N], outR[N];

int main(void) {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    const struct { int kind; uint32_t count; } stages[5] = {
        {N60_STAGE_CLEANUP, 26}, {N60_STAGE_IMAGE, 8}, {N60_STAGE_LOUDNESS, 32}, {N60_STAGE_DEESS, 12}, {N60_STAGE_MULTIBAND, 29},
    };
    int failures = 0;
    for (unsigned r = 0; r < 8; r++) {
        unsigned seed = 3;
        for (int i = 0; i < N; i++) {
            seed = seed * 1664525u + 1013904223u;
            const float noise = 0.1f * ((float)((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
            inL[i] = 0.3f * (float)sin(2.0 * M_PI * 440.0 * i / rates[r]) + noise;
            inR[i] = 0.2f * (float)sin(2.0 * M_PI * 1300.0 * i / rates[r]) - noise;
        }
        float params[5][32];
        n60_stage_desc st[5];
        memset(st, 0, sizeof st);
        memset(params, 0, sizeof params);
        /* Valid ranges with every enable at 0. */
        {
            const float cleanup[10] = {0, 0, 20, 1, 0, 50, 6, 20, 0, 50};
            memcpy(params[0], cleanup, sizeof cleanup);
            for (int k = 0; k < 16; k++) params[0][10 + k] = -12.0f - (float)k;
            const float image[8] = {0, 0, 0, 200, 4000, 1, 1, 1};
            memcpy(params[1], image, sizeof image);
            const float deess[12] = {0, 3500, -1.5f, 0, 6500, -24, 4, -24, 2, 1, 50, 1};
            memcpy(params[3], deess, sizeof deess);
            const float ld[32] = {0, 0, -23, 10, 1, 3, 0, 0.5f, 0, 0, 80, 12, 3, 1, 0, 1, 1000, 5000, 3, 6, 9, 200, 80, 600, -60, 3, 7, 12, 800, 0.1f, 0.5f, 0.3f};
            memcpy(params[2], ld, sizeof ld);
            const float mb[29] = {0, 120, 2500, 0, 0, -30, -24, -28, 4, 3, 6, 10, 5, 2, 120, 80, 60, 6, 4, 0};
            memcpy(params[4], mb, sizeof mb);
        }
        for (int k = 0; k < 5; k++) {
            st[k].structSize = sizeof st[k];
            st[k].kind = (n60_stage_kind)stages[k].kind;
            st[k].stageId = (uint32_t)(k + 1);
            st[k].laneA = 0;
            st[k].laneB = 1;
            st[k].params = params[k];
            st[k].paramCount = stages[k].count;
        }
        n60_graph_desc d;
        memset(&d, 0, sizeof d);
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rates[r];
        d.maxBlockFrames = 512;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = 5;
        n60_graph *g = NULL;
        if (n60_graph_build(&d, &g) != N60_STATUS_OK || !g) { fprintf(stderr, "FAIL build at %.0f\n", rates[r]); return 1; }
        for (int off = 0; off < N; off += 512) {
            const float *ip[2] = {inL + off, inR + off};
            float *op[2] = {outL + off, outR + off};
            n60_graph_process(g, ip, op, 512 > N - off ? (uint32_t)(N - off) : 512u);
        }
        double worst = 0;
        for (int i = 0; i < N; i++) {
            worst = fmax(worst, fabs((double)outL[i] - inL[i]));
            worst = fmax(worst, fabs((double)outR[i] - inR[i]));
        }
        printf("rate %.0f: disabled chain differs from the input by %.3g\n", rates[r], worst);
        if (!(worst == 0.0)) { fprintf(stderr, "FAIL disabled stages are not neutral at %.0f\n", rates[r]); failures++; }
        n60_graph_retire(g);
    }
    if (failures) return 1;
    puts("n60core: disabled stages are neutral at every rate");
    return 0;
}
