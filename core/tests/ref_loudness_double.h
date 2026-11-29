/* E23 K2b (G8): a double-precision reference for the LOUDNESS stage (loudness match, loudness contour simple and per-band,
 * dialogue leveler), used by test_loudness_parity.c in place of the deleted float kernel. Public specifications:
 * ITU-R BS.1770-4 for the K-weighting filters and the -0.691 LUFS offset, the RBJ Audio EQ Cookbook for the biquads (designed
 * in double by N60BiquadDesignDouble), a one-pole smoother for every level and gain. Every coefficient, state, level, gain and
 * smoothing step is double, with exact log10 and pow per sample, and nothing is rounded to float between steps.
 *
 * Input is the float parameter block the stage receives (32 values; see test_loudness_parity.c params()). The stage runs
 * match, contour, then leveler on one stereo sample, and parks each part when it is disabled and has decayed to neutral. */
#ifndef REF_LOUDNESS_DOUBLE_H
#define REF_LOUDNESS_DOUBLE_H

#include <math.h>
#include <string.h>

#include "n60/biquad.h"

typedef struct { double b0, b1, b2, a1, a2; } RefLdBq;
typedef struct { double z1, z2; } RefLdState;

typedef struct {
    double rate;
    float p[32];
    double master;
    RefLdBq kHp, kShelf, lowShelf, highShelf, lowBand, highBand, dlgHp, dlgLp;
    double bypassPole, measurePole, attackPole, releasePole, respPole;
    double dlgDetPole, dlgAtkPole, dlgRelPole, dlgEnvPole, dlgMeasPole, modHpPole, modLpPole;
    /* match */
    RefLdState kHpL, kHpR, kShL, kShR;
    double meanSquare, matchGain;
    int primed, matchParked;
    /* contour */
    RefLdState lsL, lsR, hsL, hsR, lbL, lbR, hbL, hbR;
    double mix, lowGain, highGain, phons;
    int contourParked;
    /* leveler */
    RefLdState dhL, dhR, dlL, dlR;
    double dlgProgMs, dlgBandMs, dlgEnv, dlgPrev, dlgModHp, dlgModLp, dlgModMs, dlgBoost;
    double dlgProgDb, dlgBandDb, dlgGap, dlgConf;
    int dlgParked;
} RefLd;

static double refLdPole(double rate, double ms) {
    if (ms < 0.05) ms = 0.05;
    if (ms > 5000.0) ms = 5000.0;
    return exp(-1.0 / (rate * ms / 1000.0));
}

static RefLdBq refLdDesign(N60BiquadFilterType type, double rate, double f, double gainDb, double q) {
    double d[5] = {1, 0, 0, 0, 0};
    N60BiquadDesignDouble(type, rate, f, gainDb, q, d);
    RefLdBq r = {d[0], d[1], d[2], d[3], d[4]};
    return r;
}

static double refLdRun(const RefLdBq *c, RefLdState *s, double in) {
    const double out = c->b0 * in + s->z1;
    s->z1 = c->b1 * in - c->a1 * out + s->z2;
    s->z2 = c->b2 * in - c->a2 * out;
    return out;
}

static void refLdDesign3(RefLd *m) {
    const double rate = m->rate;
    const double strength = (double)m->p[7];
    m->kHp = refLdDesign(N60BiquadFilterTypeHighPass, rate, 38.13547087602444, 0.0, 0.5003270373238773);
    m->kShelf = refLdDesign(N60BiquadFilterTypeHighShelf, rate, 1681.974450955533, 3.999843853973347, 0.7071752369554196);
    m->lowShelf = refLdDesign(N60BiquadFilterTypeLowShelf, rate, 120.0, 6.0 * strength, 0.7071067811865476);
    m->highShelf = refLdDesign(N60BiquadFilterTypeHighShelf, rate, 8000.0, 3.0 * strength, 0.7071067811865476);
    m->lowBand = refLdDesign(N60BiquadFilterTypeLowPass, rate, 120.0, 0.0, 0.7071067811865476);
    m->highBand = refLdDesign(N60BiquadFilterTypeHighPass, rate, 8000.0, 0.0, 0.7071067811865476);
    m->dlgHp = refLdDesign(N60BiquadFilterTypeHighPass, rate, (double)m->p[16], 0.0, 0.7071067811865476);
    m->dlgLp = refLdDesign(N60BiquadFilterTypeLowPass, rate, (double)m->p[17], 0.0, 0.7071067811865476);
    m->bypassPole = refLdPole(rate, 5.0);
    m->measurePole = exp(-1.0 / (rate * 3.0));
    m->attackPole = refLdPole(rate, 1000.0 * (double)m->p[4]);
    m->releasePole = refLdPole(rate, 1000.0 * (double)m->p[5]);
    m->respPole = refLdPole(rate, 50.0);
    m->dlgDetPole = refLdPole(rate, (double)m->p[21]);
    m->dlgAtkPole = refLdPole(rate, (double)m->p[22]);
    m->dlgRelPole = refLdPole(rate, (double)m->p[23]);
    m->dlgEnvPole = refLdPole(rate, (double)m->p[27]);
    m->dlgMeasPole = refLdPole(rate, (double)m->p[28]);
    m->modHpPole = exp(-2.0 * M_PI * (double)m->p[25] / rate);
    m->modLpPole = exp(-2.0 * M_PI * (double)m->p[26] / rate);
}

static void refLdInit(RefLd *m, double rate, const float p[32]) {
    memset(m, 0, sizeof *m);
    m->rate = rate;
    memcpy(m->p, p, sizeof m->p);
    m->master = (double)p[13];
    m->matchParked = m->contourParked = m->dlgParked = 1;
    refLdDesign3(m);
}

/* A live parameter write. Filter designs depend only on values the test does not change live; the poles and gates are
 * re-read per sample from p, so only the master gain and the on flags move. */
static void refLdSet(RefLd *m, const float p[32]) {
    memcpy(m->p, p, sizeof m->p);
    m->master = (double)p[13];
}

static double refLdDb(double x) { return 20.0 * log10(fmax(x, 1.0e-12)); }
static double refLdSmooth(double cur, double target, double pole) { return target + pole * (cur - target); }
static int refLdNear0(double v) { return fabs(v) <= 1.0e-5; }
static double refLdClamp(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }

static double refLdLufs(const RefLd *m) { return -0.691 + 10.0 * log10(fmax(m->meanSquare, 1.0e-12)); }

static void refLdProcess(RefLd *m, double *left, double *right) {
    const float *p = m->p;
    const int matchOn = p[0] > 0.5f, contourOn = p[6] > 0.5f, perBand = p[8] > 0.5f, levelerOn = p[14] > 0.5f;
    const int integrated = p[9] > 0.5f;

    /* Match */
    {
        const int needed = matchOn || (contourOn && perBand && integrated);
        if (!(!needed && !matchOn && m->matchParked)) {
            if (needed && m->matchParked) {
                memset(&m->kHpL, 0, sizeof m->kHpL); memset(&m->kHpR, 0, sizeof m->kHpR);
                memset(&m->kShL, 0, sizeof m->kShL); memset(&m->kShR, 0, sizeof m->kShR);
                m->meanSquare = 0.0; m->primed = 0; m->matchParked = 0;
            }
            double measured = -120.0;
            if (needed) {
                double wl = refLdRun(&m->kHp, &m->kHpL, *left);
                wl = refLdRun(&m->kShelf, &m->kShL, wl);
                double wr = refLdRun(&m->kHp, &m->kHpR, *right);
                wr = refLdRun(&m->kShelf, &m->kShR, wr);
                const double inst = 0.5 * (wl * wl + wr * wr);
                if (!m->primed && inst > 1.0e-12) { m->meanSquare = inst; m->primed = 1; }
                else m->meanSquare = refLdSmooth(m->meanSquare, inst, m->measurePole);
                measured = refLdLufs(m);
            }
            if (!matchOn) {
                if (!refLdNear0(m->matchGain)) {
                    m->matchGain = refLdSmooth(m->matchGain, 0.0, m->bypassPole);
                    if (!refLdNear0(m->matchGain)) {
                        const double g = pow(10.0, m->matchGain / 20.0);
                        *left *= g; *right *= g;
                    } else m->matchGain = 0.0;
                }
                if (!needed && refLdNear0(m->matchGain)) {
                    m->matchGain = 0.0; m->meanSquare = 0.0; m->primed = 0;
                    memset(&m->kHpL, 0, sizeof m->kHpL); memset(&m->kHpR, 0, sizeof m->kHpR);
                    memset(&m->kShL, 0, sizeof m->kShL); memset(&m->kShR, 0, sizeof m->kShR);
                    m->matchParked = 1;
                }
            } else {
                m->matchParked = 0;
                double target = 0.0;
                if (!(p[1] > 0.5f && measured < -60.0)) target = refLdClamp((double)p[2] - measured, -(double)p[3], (double)p[3]);
                const double pole = target < m->matchGain ? m->attackPole : m->releasePole;
                m->matchGain = refLdSmooth(m->matchGain, target, pole);
                const double g = pow(10.0, m->matchGain / 20.0);
                *left *= g; *right *= g;
            }
        }
    }

    /* Contour */
    if (!(!contourOn && m->contourParked)) {
        const double dryL = *left, dryR = *right;
        if (contourOn && m->contourParked) {
            memset(&m->lsL, 0, sizeof m->lsL); memset(&m->lsR, 0, sizeof m->lsR);
            memset(&m->hsL, 0, sizeof m->hsL); memset(&m->hsR, 0, sizeof m->hsR);
            memset(&m->lbL, 0, sizeof m->lbL); memset(&m->lbR, 0, sizeof m->lbR);
            memset(&m->hbL, 0, sizeof m->hbL); memset(&m->hbR, 0, sizeof m->hbR);
            m->mix = 0.0; m->lowGain = 0.0; m->highGain = 0.0; m->contourParked = 0;
        }
        const double strength = (double)p[7];
        if (!perBand) {
            double wl = refLdRun(&m->lowShelf, &m->lsL, dryL);
            wl = refLdRun(&m->highShelf, &m->hsL, wl);
            double wr = refLdRun(&m->lowShelf, &m->lsR, dryR);
            wr = refLdRun(&m->highShelf, &m->hsR, wr);
            double scale = 0.0;
            const double full = pow(10.0, -30.0 / 20.0), flat = pow(10.0, -6.0 / 20.0);
            if (m->master <= full) scale = 1.0;
            else if (m->master < flat) scale = refLdClamp((-6.0 - refLdDb(m->master)) / (-6.0 + 30.0), 0.0, 1.0);
            m->mix = refLdSmooth(m->mix, contourOn ? scale : 0.0, m->bypassPole);
            m->lowGain = 6.0 * strength * m->mix;
            m->highGain = 3.0 * strength * m->mix;
            m->phons = 0.0; /* the simple contour has no reference phons */
            if (!contourOn && refLdNear0(m->mix)) {
                m->mix = 0.0; m->lowGain = 0.0; m->highGain = 0.0; m->phons = 0.0;
                memset(&m->lsL, 0, sizeof m->lsL); memset(&m->lsR, 0, sizeof m->lsR);
                memset(&m->hsL, 0, sizeof m->hsL); memset(&m->hsR, 0, sizeof m->hsR);
                m->contourParked = 1;
            } else {
                *left = dryL + (wl - dryL) * m->mix;
                *right = dryR + (wr - dryR) * m->mix;
            }
        } else {
            const double lowL = refLdRun(&m->lowBand, &m->lbL, dryL), lowR = refLdRun(&m->lowBand, &m->lbR, dryR);
            const double highL = refLdRun(&m->highBand, &m->hbL, dryL), highR = refLdRun(&m->highBand, &m->hbR, dryR);
            const double measured = refLdLufs(m);
            double est;
            if (integrated) est = (double)p[10] + (measured - (-16.0));
            else est = (double)p[10] + (refLdDb(fmax(m->master, 1.0e-12)) - (-6.0));
            m->phons = est;
            const double delta = (double)p[10] - est;
            double lowT = 0.0, highT = 0.0;
            if (contourOn && delta >= 0.0) {
                lowT = fmin((double)p[11], delta * 0.25) * strength;
                highT = fmin((double)p[11], delta * 0.125) * strength;
            } else if (contourOn) {
                const double surplus = -delta;
                lowT = -fmin((double)p[12], surplus * 0.15) * strength;
                highT = -fmin((double)p[12], surplus * 0.075) * strength;
            }
            const double pole = contourOn ? m->respPole : m->bypassPole;
            m->lowGain = refLdSmooth(m->lowGain, lowT, pole);
            m->highGain = refLdSmooth(m->highGain, highT, pole);
            if (!contourOn && refLdNear0(m->lowGain) && refLdNear0(m->highGain)) {
                m->lowGain = 0.0; m->highGain = 0.0; m->mix = 0.0; m->phons = 0.0;
                memset(&m->lbL, 0, sizeof m->lbL); memset(&m->lbR, 0, sizeof m->lbR);
                memset(&m->hbL, 0, sizeof m->hbL); memset(&m->hbR, 0, sizeof m->hbR);
                m->contourParked = 1;
            } else {
                const double lg = pow(10.0, m->lowGain / 20.0), hg = pow(10.0, m->highGain / 20.0);
                *left = dryL + lowL * (lg - 1.0) + highL * (hg - 1.0);
                *right = dryR + lowR * (lg - 1.0) + highR * (hg - 1.0);
                const double norm = fmax((double)p[11], fmax((double)p[12], 1.0));
                m->mix = refLdClamp(fmax(fabs(m->lowGain), fabs(m->highGain)) / norm, 0.0, 1.0);
            }
        }
    }

    /* Dialogue leveler */
    if (!(!levelerOn && m->dlgParked)) {
        if (levelerOn && m->dlgParked) {
            memset(&m->dhL, 0, sizeof m->dhL); memset(&m->dhR, 0, sizeof m->dhR);
            memset(&m->dlL, 0, sizeof m->dlL); memset(&m->dlR, 0, sizeof m->dlR);
            m->dlgProgMs = m->dlgBandMs = m->dlgEnv = m->dlgPrev = m->dlgModHp = m->dlgModLp = m->dlgModMs = m->dlgBoost = 0.0;
            m->dlgParked = 0;
        }
        const double dryL = *left, dryR = *right;
        double dl = refLdRun(&m->dlgHp, &m->dhL, dryL);
        dl = refLdRun(&m->dlgLp, &m->dlL, dl);
        double dr = refLdRun(&m->dlgHp, &m->dhR, dryR);
        dr = refLdRun(&m->dlgLp, &m->dlR, dr);
        const double progPower = 0.5 * (dryL * dryL + dryR * dryR);
        const double bandPower = 0.5 * (dl * dl + dr * dr);
        m->dlgProgMs = refLdSmooth(m->dlgProgMs, progPower, m->dlgDetPole);
        m->dlgBandMs = refLdSmooth(m->dlgBandMs, bandPower, m->dlgDetPole);
        m->dlgProgDb = 10.0 * log10(fmax(m->dlgProgMs, 1.0e-12));
        m->dlgBandDb = 10.0 * log10(fmax(m->dlgBandMs, 1.0e-12));
        m->dlgGap = m->dlgProgDb - m->dlgBandDb;
        m->dlgEnv = refLdSmooth(m->dlgEnv, sqrt(fmax(bandPower, 0.0)), m->dlgEnvPole);
        const double modHp = m->dlgEnv - m->dlgPrev + m->modHpPole * m->dlgModHp;
        m->dlgPrev = m->dlgEnv;
        m->dlgModHp = modHp;
        const double modLp = (1.0 - m->modLpPole) * modHp + m->modLpPole * m->dlgModLp;
        m->dlgModLp = modLp;
        m->dlgModMs = refLdSmooth(m->dlgModMs, modLp * modLp, m->dlgMeasPole);
        const double index = sqrt(fmax(m->dlgModMs, 0.0)) / fmax(m->dlgEnv, 1.0e-6);
        double mapped = (index - (double)p[29]) / fmax((double)p[30] - (double)p[29], 1.0e-6);
        mapped = refLdClamp(mapped, 0.0, 1.0);
        m->dlgConf = p[15] > 0.5f ? (double)p[31] + (1.0 - (double)p[31]) * mapped : 1.0;
        double targetBoost = 0.0;
        if (levelerOn && m->dlgProgDb >= (double)p[24]) {
            const double excess = fmax(0.0, m->dlgGap - (double)p[18]);
            const double fraction = p[19] > 1.0f ? (1.0 - 1.0 / (double)p[19]) : 0.0;
            targetBoost = fmin((double)p[20], excess * fraction) * m->dlgConf;
        }
        const double pole = !levelerOn ? m->bypassPole : (targetBoost > m->dlgBoost ? m->dlgAtkPole : m->dlgRelPole);
        m->dlgBoost = refLdSmooth(m->dlgBoost, targetBoost, pole);
        if (!levelerOn && refLdNear0(m->dlgBoost)) {
            m->dlgBoost = 0.0;
            m->dlgProgMs = m->dlgBandMs = m->dlgEnv = m->dlgPrev = m->dlgModHp = m->dlgModLp = m->dlgModMs = 0.0;
            m->dlgProgDb = m->dlgBandDb = m->dlgGap = m->dlgConf = 0.0;
            memset(&m->dhL, 0, sizeof m->dhL); memset(&m->dhR, 0, sizeof m->dhR);
            memset(&m->dlL, 0, sizeof m->dlL); memset(&m->dlR, 0, sizeof m->dlR);
            m->dlgParked = 1;
        } else {
            const double g = pow(10.0, m->dlgBoost / 20.0);
            *left = dryL + dl * (g - 1.0);
            *right = dryR + dr * (g - 1.0);
        }
    }
}

#endif
