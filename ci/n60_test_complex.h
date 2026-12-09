/* Portable double-precision complex arithmetic for the E4 C harnesses and probes (E21 S14 part 2, gap G77).
 *
 * The harnesses used C99 <complex.h> (`double complex`, `I`, cexp, cabs, carg). clang-cl compiles C against the MSVC
 * UCRT, whose <complex.h> has no `complex` keyword macro, no `I` and no complex operators, so Windows could not build
 * them. This header is a plain struct with inline functions: the same maths on every compiler, test code only. */
#ifndef N60_TEST_COMPLEX_H
#define N60_TEST_COMPLEX_H

#include <math.h>

typedef struct n60cx {
    double re;
    double im;
} n60cx;

static inline n60cx cx(double re, double im) {
    n60cx z;
    z.re = re;
    z.im = im;
    return z;
}
static inline n60cx cx_add(n60cx a, n60cx b) { return cx(a.re + b.re, a.im + b.im); }
static inline n60cx cx_sub(n60cx a, n60cx b) { return cx(a.re - b.re, a.im - b.im); }
static inline n60cx cx_mul(n60cx a, n60cx b) { return cx(a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re); }
static inline n60cx cx_scale(n60cx a, double s) { return cx(a.re * s, a.im * s); }
static inline n60cx cx_neg(n60cx a) { return cx(-a.re, -a.im); }
static inline n60cx cx_div(n60cx a, n60cx b) {
    const double d = b.re * b.re + b.im * b.im;
    return cx((a.re * b.re + a.im * b.im) / d, (a.im * b.re - a.re * b.im) / d);
}
/* exp(i theta) */
static inline n60cx cx_expi(double theta) { return cx(cos(theta), sin(theta)); }
static inline double cx_abs(n60cx a) { return hypot(a.re, a.im); }
static inline double cx_arg(n60cx a) { return atan2(a.im, a.re); }

#endif
