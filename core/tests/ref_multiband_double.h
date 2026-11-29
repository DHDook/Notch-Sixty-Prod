/* E23 K2b (G8): a double-precision reference for the three-band MULTIBAND stage, used by test_multiband_parity.c in place of
 * the deleted float kernel. It follows the derivation in core/src/stages_multiband.cpp (public specifications: Linkwitz and
 * Riley, JAES 1976, for the split; Giannoulis, Massberg and Reiss, JAES 60(6), 2012, for the soft-knee compressor) but is
 * written independently: every coefficient, state, level, gain and smoothing step is double, with exact log10 and pow per
 * sample, and no value is rounded to float between steps. The residual-mid split (dry - low - high) is the one the 29-value
 * parameter block selects. Inputs are the float parameter block the stage receives (read as double).
 *
 * Live behaviour mirrored from the stage: a crossover corner edit keeps the previous filters for a 5 ms linear blend, and a
 * disabled stage ramps its gains to zero with the 5 ms bypass pole, then parks (state cleared, signal passed through). */
#ifndef REF_MULTIBAND_DOUBLE_H
#define REF_MULTIBAND_DOUBLE_H

#include <math.h>
#include <string.h>

#define REF_MB_BANDS 3
#define REF_MB_SECTIONS 4

typedef struct { double b0, b1, b2, a1, a2; } RefBq;
typedef struct { double z1, z2; } RefBqState;

typedef struct {
    RefBq lp[REF_MB_SECTIONS], hp[REF_MB_SECTIONS];
    int lpCount, hpCount;
} RefXover;

typedef struct {
    RefBqState lpL[REF_MB_SECTIONS], lpR[REF_MB_SECTIONS], hpL[REF_MB_SECTIONS], hpR[REF_MB_SECTIONS];
} RefXState;

typedef struct {
    double rate;
    float p[29];
    RefXover x, oldX;
    RefXState xs, oldXs;
    RefBq sc[REF_MB_BANDS];
    RefBqState scL[REF_MB_BANDS], scR[REF_MB_BANDS];
    double gain[REF_MB_BANDS];
    double blend;   /* weight of the new filters during a corner edit */
    int blending, parked;
} RefMb;

static RefBq refMbRbj(int highPass, double rate, double f, double q) {
    const double w = 2.0 * M_PI * f / rate, c = cos(w), a = sin(w) / (2.0 * q);
    const double a0 = 1.0 + a;
    RefBq r;
    const double b0 = highPass ? (1.0 + c) * 0.5 : (1.0 - c) * 0.5;
    const double b1 = highPass ? -(1.0 + c) : (1.0 - c);
    r.b0 = b0 / a0; r.b1 = b1 / a0; r.b2 = b0 / a0; r.a1 = -2.0 * c / a0; r.a2 = (1.0 - a) / a0;
    return r;
}

static double refMbRun(const RefBq *c, RefBqState *s, double in) {
    const double out = c->b0 * in + s->z1;
    s->z1 = c->b1 * in - c->a1 * out + s->z2;
    s->z2 = c->b2 * in - c->a2 * out;
    return out;
}

static void refMbDesignCorner(RefMb *m, int corner, double hz) {
    RefXover *x = &m->x;
    const int lr8 = m->p[corner == 0 ? 3 : 4] != 0.0f;
    const double q4[2] = {0.7071067811865476, 0.7071067811865476};
    const double q8[4] = {0.5411961001461970, 1.3065629648763766, 0.5411961001461970, 1.3065629648763766};
    const int n = lr8 ? 4 : 2;
    for (int i = 0; i < n; i++) {
        const double q = lr8 ? q8[i] : q4[i];
        if (corner == 0) x->lp[i] = refMbRbj(0, m->rate, hz, q); else x->hp[i] = refMbRbj(1, m->rate, hz, q);
    }
    if (corner == 0) x->lpCount = n; else x->hpCount = n;
}

static void refMbDesignSidechain(RefMb *m, int band) {
    const double hz = (double)m->p[20 + band];
    if (hz > 0.0) m->sc[band] = refMbRbj(1, m->rate, hz, 0.7071067811865476);
    else { m->sc[band].b0 = 1.0; m->sc[band].b1 = m->sc[band].b2 = m->sc[band].a1 = m->sc[band].a2 = 0.0; }
}

static void refMbInit(RefMb *m, double rate, const float p[29]) {
    memset(m, 0, sizeof *m);
    m->rate = rate;
    memcpy(m->p, p, sizeof m->p);
    refMbDesignCorner(m, 0, (double)p[1]);
    refMbDesignCorner(m, 1, (double)p[2]);
    for (int b = 0; b < REF_MB_BANDS; b++) refMbDesignSidechain(m, b);
    m->parked = 1;
}

/* A live parameter write: every value except the two slopes (topology). A corner change starts the 5 ms blend. */
static void refMbSet(RefMb *m, const float p[29]) {
    const int edit = p[1] != m->p[1] || p[2] != m->p[2];
    const float slope3 = m->p[3], slope4 = m->p[4];
    if (edit && !m->blending) { m->oldX = m->x; m->oldXs = m->xs; m->blend = 0.0; m->blending = 1; }
    const float oldLow = m->p[1], oldHigh = m->p[2];
    memcpy(m->p, p, sizeof m->p);
    m->p[3] = slope3; m->p[4] = slope4;
    if (p[1] != oldLow) refMbDesignCorner(m, 0, (double)p[1]);
    if (p[2] != oldHigh) refMbDesignCorner(m, 1, (double)p[2]);
    for (int b = 0; b < REF_MB_BANDS; b++) refMbDesignSidechain(m, b);
}

static double refMbPole(double rate, double ms) {
    if (ms < 0.05) ms = 0.05;
    if (ms > 5000.0) ms = 5000.0;
    return exp(-1.0 / (rate * ms / 1000.0));
}

static double refMbTarget(double detDb, double thr, double ratio, double knee) {
    const double over = detDb - thr, slope = 1.0 / ratio - 1.0;
    if (knee <= 0.0) return over > 0.0 ? slope * over : 0.0;
    const double half = knee * 0.5;
    if (over >= half) return slope * over;
    if (over > -half) { const double t = over + half; return slope * t * t / (2.0 * knee); }
    return 0.0;
}

static void refMbSplit(const RefXover *x, RefXState *s, double l, double r, double bl[3], double br[3]) {
    double lowL = l, lowR = r, highL = l, highR = r;
    for (int i = 0; i < x->lpCount; i++) { lowL = refMbRun(&x->lp[i], &s->lpL[i], lowL); lowR = refMbRun(&x->lp[i], &s->lpR[i], lowR); }
    for (int i = 0; i < x->hpCount; i++) { highL = refMbRun(&x->hp[i], &s->hpL[i], highL); highR = refMbRun(&x->hp[i], &s->hpR[i], highR); }
    bl[0] = lowL; bl[2] = highL; br[0] = lowR; br[2] = highR;
    bl[1] = l - lowL - highL; br[1] = r - lowR - highR;
}

/* One stereo sample in place. */
static void refMbProcess(RefMb *m, double *left, double *right) {
    const int enabled = m->p[0] > 0.5f;
    if (!enabled && m->parked) return;
    if (enabled && m->parked) {
        memset(&m->xs, 0, sizeof m->xs); memset(m->scL, 0, sizeof m->scL); memset(m->scR, 0, sizeof m->scR);
        for (int b = 0; b < REF_MB_BANDS; b++) m->gain[b] = 0.0;
        m->parked = 0;
    }
    const double dryL = *left, dryR = *right;
    double bl[3], br[3];
    refMbSplit(&m->x, &m->xs, dryL, dryR, bl, br);
    if (m->blending) {
        double ol[3], orr[3];
        refMbSplit(&m->oldX, &m->oldXs, dryL, dryR, ol, orr);
        m->blend = fmin(1.0, m->blend + 1.0 / (m->rate * 0.005));
        const double w = m->blend;
        for (int b = 0; b < 3; b++) {
            if (b == 1) continue;
            bl[b] = ol[b] + w * (bl[b] - ol[b]);
            br[b] = orr[b] + w * (br[b] - orr[b]);
        }
        bl[1] = dryL - bl[0] - bl[2];
        br[1] = dryR - br[0] - br[2];
        if (w >= 1.0) m->blending = 0;
    }
    double outL = 0.0, outR = 0.0;
    int neutral = 1;
    const double bypassPole = refMbPole(m->rate, 5.0);
    for (int b = 0; b < REF_MB_BANDS; b++) {
        double target = 0.0;
        if (enabled) {
            const double dl = refMbRun(&m->sc[b], &m->scL[b], bl[b]);
            const double dr = refMbRun(&m->sc[b], &m->scR[b], br[b]);
            const double det = fmax(fabs(dl), fabs(dr));
            const double detDb = 20.0 * log10(fmax(det, 1.0e-12));
            target = refMbTarget(detDb, m->p[5 + b], m->p[8 + b], m->p[17 + b]) + (double)m->p[23 + b];
        }
        double coef;
        if (!enabled) coef = bypassPole;
        else if (target < m->gain[b]) coef = refMbPole(m->rate, (double)m->p[11 + b]);
        else coef = refMbPole(m->rate, (double)m->p[14 + b]);
        m->gain[b] = target + coef * (m->gain[b] - target);
        if (fabs(m->gain[b]) <= 1.0e-5) m->gain[b] = 0.0; else neutral = 0;
        const double g = pow(10.0, m->gain[b] / 20.0);
        outL += bl[b] * g;
        outR += br[b] * g;
    }
    if (!enabled && neutral) {
        memset(&m->xs, 0, sizeof m->xs); memset(m->scL, 0, sizeof m->scL); memset(m->scR, 0, sizeof m->scR);
        m->parked = 1;
        return;
    }
    *left = outL;
    *right = outR;
}

/* The gain reduction the stage reads back for a band: net of the make-up, never negative. */
static double refMbReadback(const RefMb *m, int band) { return fmax(0.0, (double)m->p[23 + band] - m->gain[band]); }

#endif
