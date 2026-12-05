// E35 S1: behavioural tests for the crosstalk cancellation designer (n60/xtc.h) at the eight standard rates.
// The test builds its own free-field plants in the time domain (windowed-sinc fractional delays, 1/r gains), runs the
// designed filters through them and measures the result at the two ears with its own direct DFT. Everything is
// deterministic (seeded xorshift for the random measured plants).
#include "n60/n60.h"
#include "n60/xtc.h"

#include <cmath>
#include <complex>
#include <cstdio>
#include <cstring>
#include <vector>

static int failures = 0;
#define CHECKF(cond, ...)                                                      \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL %s:%d ", __FILE__, __LINE__);           \
            std::fprintf(stderr, __VA_ARGS__);                                 \
            std::fprintf(stderr, "\n");                                        \
            ++failures;                                                        \
        }                                                                      \
    } while (0)

typedef std::complex<double> Cx;
typedef std::vector<float> Buf;
static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
static const int kSincHalf = 64;

static uint32_t rngState = 7;
static double urand() {
    rngState ^= rngState << 13;
    rngState ^= rngState >> 17;
    rngState ^= rngState << 5;
    return static_cast<double>(rngState) / 4294967296.0;
}

// Adds g * delta(t - delay) as a Hann-windowed sinc into out.
static void addImpulse(Buf &out, double delayFrames, double g) {
    const long centre = static_cast<long>(std::floor(delayFrames));
    for (long i = centre - kSincHalf; i <= centre + kSincHalf + 1; ++i) {
        if (i < 0 || i >= static_cast<long>(out.size())) continue;
        const double x = static_cast<double>(i) - delayFrames;
        const double s = std::fabs(x) < 1e-12 ? 1.0 : std::sin(kPi * x) / (kPi * x);
        const double w = std::fabs(x) >= kSincHalf + 1 ? 0.0 : 0.5 + 0.5 * std::cos(kPi * x / (kSincHalf + 1));
        out[static_cast<size_t>(i)] += static_cast<float>(g * s * w);
    }
}

struct Plant {
    Buf h[2][2];  // [ear][speaker]
    double r[2][2];
};

// Free-field plant from a geometry, in the time domain: gain 1/r, delay r/c plus a common offset.
static Plant freeField(const n60_xtc_geometry &g, double fs, size_t len, double offsetFrames, double gain) {
    Plant p;
    const double ex[2] = {-0.5 * g.ear_spacing_m, 0.5 * g.ear_spacing_m};
    const double sx[2] = {g.left_x_m, g.right_x_m};
    const double sy[2] = {g.left_y_m, g.right_y_m};
    for (int e = 0; e < 2; ++e) {
        for (int s = 0; s < 2; ++s) {
            p.r[e][s] = std::hypot(sx[s] - ex[e], sy[s]);
            p.h[e][s].assign(len, 0.0f);
            addImpulse(p.h[e][s], offsetFrames + p.r[e][s] / g.speed_of_sound_m_s * fs, gain / p.r[e][s]);
        }
    }
    return p;
}

static Cx dtft(const float *x, size_t n, double f, double fs) {
    double re = 0.0, im = 0.0;
    const double w = -2.0 * kPi * f / fs;
    for (size_t i = 0; i < n; ++i) {
        re += x[i] * std::cos(w * static_cast<double>(i));
        im += x[i] * std::sin(w * static_cast<double>(i));
    }
    return Cx(re, im);
}

// Separation at the ears (own over other, power sums over 200 Hz .. 8 kHz in 50 Hz steps), from the filters run
// through the plant (products of DTFTs = the spectra of the time-domain convolutions).
static double separationDb(const Plant &p, const Buf &filters, uint32_t taps, double fs) {
    double own = 0.0, other = 0.0;
    for (double f = 200.0; f <= 8000.0 + 1e-9; f += 50.0) {
        Cx H[2][2], C[2][2];
        for (int e = 0; e < 2; ++e)
            for (int s = 0; s < 2; ++s) H[e][s] = dtft(p.h[e][s].data(), p.h[e][s].size(), f, fs);
        for (int s = 0; s < 2; ++s)
            for (int j = 0; j < 2; ++j) C[s][j] = dtft(filters.data() + (s * 2 + j) * taps, taps, f, fs);
        for (int j = 0; j < 2; ++j) {
            const Cx ownEar = H[j][0] * C[0][j] + H[j][1] * C[1][j];
            const Cx otherEar = H[1 - j][0] * C[0][j] + H[1 - j][1] * C[1][j];
            own += std::norm(ownEar);
            other += std::norm(otherEar);
        }
    }
    return 10.0 * std::log10(own / other);
}

static n60_xtc_responses responsesOf(const Plant &p) {
    n60_xtc_responses r;
    std::memset(&r, 0, sizeof r);
    r.struct_size = sizeof r;
    r.length = static_cast<uint32_t>(p.h[0][0].size());
    r.left_speaker_left_ear = p.h[0][0].data();
    r.left_speaker_right_ear = p.h[1][0].data();
    r.right_speaker_left_ear = p.h[0][1].data();
    r.right_speaker_right_ear = p.h[1][1].data();
    return r;
}

// Largest row gain |C_i0| + |C_i1| of the realised filters on a dense grid from 0 to fs/2.
static double denseMaxGainDb(const Buf &filters, uint32_t taps, double fs) {
    double mx = 0.0;
    const int points = 1500;
    for (int k = 0; k <= points; ++k) {
        const double f = 0.5 * fs * k / points;
        for (int s = 0; s < 2; ++s) {
            const double row = std::abs(dtft(filters.data() + (s * 2) * taps, taps, f, fs)) +
                               std::abs(dtft(filters.data() + (s * 2 + 1) * taps, taps, f, fs));
            mx = std::fmax(mx, row);
        }
    }
    return 20.0 * std::log10(mx);
}

static void testAbi() {
    n60_core_abi_info info;
    std::memset(&info, 0, sizeof info);
    info.structSize = sizeof info;
    CHECKF(n60_core_abi(&info, sizeof info) == 1, "core abi");
    CHECKF(info.xtcVersion == N60_XTC_ABI_VERSION, "xtc version %u", info.xtcVersion);
    CHECKF(info.xtcOptionsSize == sizeof(n60_xtc_options), "xtc options size");
    CHECKF(n60_xtc_abi_version() == N60_XTC_ABI_VERSION, "abi call");
}

// Separation at the ears on the reference model (speakers at +-30 degrees, 2 m) at the eight rates, against the
// designer's own prediction, and the same figure at every rate.
static void testSeparationAtRates() {
    double lo = 1e9, hi = -1e9;
    for (double fs : kRates) {
        n60_xtc_options o;
        n60_xtc_geometry g;
        CHECKF(n60_xtc_defaults(fs, &o) == N60_XTC_OK, "defaults %.0f", fs);
        CHECKF(n60_xtc_geometry_symmetric(30.0, 2.0, &g) == N60_XTC_OK, "geometry");
        Buf filt(4u * o.tap_count);
        n60_xtc_info info;
        std::memset(&info, 0, sizeof info);
        info.struct_size = sizeof info;
        CHECKF(n60_xtc_design_model(&o, &g, filt.data(), filt.size(), &info) == N60_XTC_OK, "design %.0f", fs);
        CHECKF(info.struct_size == sizeof info && info.tap_count == o.tap_count, "info header");
        CHECKF(info.latency_frames == o.tap_count / 2, "latency");
        CHECKF(o.tap_count >= 0.04 * fs && o.tap_count < 0.08 * fs, "taps %u at %.0f", o.tap_count, fs);
        const Plant p = freeField(g, fs, static_cast<size_t>(0.02 * fs) + 2 * kSincHalf, kSincHalf + 2.0, 1.0);
        const double sep = separationDb(p, filt, o.tap_count, fs);
        // Without the canceller the free-field plant at +-30 degrees separates the ears by about 0.4 dB.
        Buf ident(4u * o.tap_count, 0.0f);
        ident[0] = 1.0f;
        ident[3u * o.tap_count] = 1.0f;
        const double sepOff = separationDb(p, ident, o.tap_count, fs);
        CHECKF(sepOff < 1.0, "plant alone separates by %.2f dB", sepOff);
        CHECKF(sep >= 12.0, "separation %.2f dB at %.0f", sep, fs);
        CHECKF(std::fabs(sep - info.predicted_separation_db) < 1.5, "measured %.2f vs predicted %.2f at %.0f", sep,
               info.predicted_separation_db, fs);
        lo = std::fmin(lo, sep);
        hi = std::fmax(hi, sep);
        std::printf("xtc %6.0f Hz: taps %5u separation %.2f dB (predicted %.2f), max gain %.2f dB (bound %.2f)\n", fs,
                    o.tap_count, sep, info.predicted_separation_db, info.max_gain_db, info.gain_bound_db);
    }
    CHECKF(hi - lo < 1.5, "separation spread over rates %.2f dB", hi - lo);
}

// Regularisation is the same whatever responses are given: recovered from the realised filters through
// beta = Re <C, H^H - H^H H C> / |C|^2 at each frequency, for several plants, it is the options value.
static void testConstantRegularisation() {
    const double fs = 48000.0;
    const double betas[] = {0.01, 0.05, 0.2};
    const double angles[] = {10.0, 30.0, 45.0};
    for (double beta : betas) {
        for (double ang : angles) {
            n60_xtc_options o;
            n60_xtc_geometry g;
            n60_xtc_defaults(fs, &o);
            o.regularisation = beta;
            n60_xtc_geometry_symmetric(ang, 1.5, &g);
            Buf filt(4u * o.tap_count);
            n60_xtc_info info;
            info.struct_size = sizeof(n60_xtc_info);
            CHECKF(n60_xtc_design_model(&o, &g, filt.data(), filt.size(), &info) == N60_XTC_OK, "design");
            CHECKF(info.regularisation == beta, "reported beta");
            double rMin = 1e9, r[2][2];
            const double ex[2] = {-0.5 * g.ear_spacing_m, 0.5 * g.ear_spacing_m};
            const double sx[2] = {g.left_x_m, g.right_x_m}, sy[2] = {g.left_y_m, g.right_y_m};
            for (int e = 0; e < 2; ++e)
                for (int s = 0; s < 2; ++s) rMin = std::fmin(rMin, r[e][s] = std::hypot(sx[s] - ex[e], sy[s]));
            double worst = 0.0;
            for (double f = 300.0; f <= 12000.0; f *= 1.07) {
                const double w = 2.0 * kPi * f;
                Cx H[2][2], C[2][2];
                for (int e = 0; e < 2; ++e)
                    for (int s = 0; s < 2; ++s)
                        H[e][s] = info.plant_scale * (rMin / r[e][s]) * std::exp(Cx(0.0, -w * (r[e][s] - rMin) / g.speed_of_sound_m_s));
                const Cx undelay = std::exp(Cx(0.0, w * info.latency_frames / fs));
                for (int s = 0; s < 2; ++s)
                    for (int j = 0; j < 2; ++j) C[s][j] = dtft(filt.data() + (s * 2 + j) * o.tap_count, o.tap_count, f, fs) * undelay;
                // R = H^H - H^H H C; beta_est = Re sum conj(C) R / sum |C|^2.
                double num = 0.0, den = 0.0;
                for (int s = 0; s < 2; ++s) {
                    for (int j = 0; j < 2; ++j) {
                        Cx hhc = 0.0;
                        for (int e = 0; e < 2; ++e) hhc += std::conj(H[e][s]) * (H[e][0] * C[0][j] + H[e][1] * C[1][j]);
                        const Cx resid = std::conj(H[j][s]) - hhc;
                        num += (std::conj(C[s][j]) * resid).real();
                        den += std::norm(C[s][j]);
                    }
                }
                worst = std::fmax(worst, std::fabs(num / den / beta - 1.0));
            }
            CHECKF(worst < 0.05, "beta %.3f angle %.0f: recovered regularisation off by %.1f%%", beta, ang, 100.0 * worst);
        }
    }
}

// Total gain stays inside the bound given to E9, on model and random measured plants, for several beta and strength.
static void testHeadroom() {
    int overBound = 0;
    const double fs = 96000.0;
    const double betas[] = {0.01, 0.05, 0.2};
    const double strengths[] = {0.0, 0.5, 1.0};
    for (double beta : betas) {
        for (double a : strengths) {
            for (int trial = 0; trial < 3; ++trial) {
                n60_xtc_options o;
                n60_xtc_defaults(fs, &o);
                o.regularisation = beta;
                o.strength = a;
                Buf filt(4u * o.tap_count);
                n60_xtc_info info;
                info.struct_size = sizeof(n60_xtc_info);
                int32_t rc;
                if (trial == 0) {
                    n60_xtc_geometry g;
                    n60_xtc_geometry_symmetric(20.0, 1.2, &g);
                    rc = n60_xtc_design_model(&o, &g, filt.data(), filt.size(), &info);
                } else {
                    // A measured-looking plant: direct paths plus seeded reflections.
                    n60_xtc_geometry g;
                    n60_xtc_geometry_symmetric(15.0 + 20.0 * urand(), 1.0 + 2.0 * urand(), &g);
                    Plant p = freeField(g, fs, static_cast<size_t>(0.03 * fs), 300.0, 0.3);
                    for (int e = 0; e < 2; ++e)
                        for (int s = 0; s < 2; ++s)
                            for (int k = 0; k < 6; ++k)
                                addImpulse(p.h[e][s], 400.0 + urand() * 0.02 * fs, (urand() - 0.5) * 0.2);
                    const n60_xtc_responses resp = responsesOf(p);
                    rc = n60_xtc_design_measured(&o, &resp, filt.data(), filt.size(), &info);
                }
                CHECKF(rc == N60_XTC_OK, "design rc %d", rc);
                const double bound = n60_xtc_gain_bound_db(beta, a);
                CHECKF(info.gain_bound_db == bound, "bound reported");
                CHECKF(info.headroom_db >= bound + 0.35 && info.headroom_db >= info.max_gain_db + 0.35, "headroom figure");
                if (info.max_gain_db > bound) {
                    ++overBound;  // a reflective plant whose cut filters overshoot the ideal bound
                    CHECKF(std::fabs(info.headroom_db - info.max_gain_db - 0.35) < 1e-9, "headroom follows the realised gain");
                }
                // On the free-field model the realised filters stay within the a-priori bound itself.
                if (trial == 0) {
                    CHECKF(info.max_gain_db <= bound + 0.1, "model gain %.2f dB over bound %.2f", info.max_gain_db, bound);
                }
                // The test's own dense scan (independent of the design grid) stays inside the E9 figure.
                if (trial == 1 || (trial == 0 && a == 1.0)) {
                    const double dense = denseMaxGainDb(filt, o.tap_count, fs);
                    CHECKF(dense <= info.headroom_db, "dense gain %.2f dB over headroom %.2f", dense, info.headroom_db);
                }
            }
        }
    }
    CHECKF(overBound > 0, "no reflective plant overshot the bound; the headroom-follows-gain path is untested");
    // The bound depends on beta and strength only, and strength 0 is unity.
    CHECKF(std::fabs(n60_xtc_gain_bound_db(0.05, 0.0)) < 1e-12, "strength 0 bound");
    CHECKF(std::fabs(n60_xtc_gain_bound_db(0.05, 1.0) - 20.0 * std::log10(std::sqrt(2.0) / (2.0 * std::sqrt(0.05)))) < 1e-12,
           "bound formula");
}

// The same input gives the same filters, bit for bit; strength 0 is a pure delay of tap_count / 2.
static void testDeterminismAndStrengthZero() {
    for (double fs : kRates) {
        n60_xtc_options o;
        n60_xtc_geometry g;
        n60_xtc_defaults(fs, &o);
        n60_xtc_geometry_symmetric(25.0, 1.8, &g);
        Buf a(4u * o.tap_count), b(4u * o.tap_count);
        n60_xtc_design_model(&o, &g, a.data(), a.size(), nullptr);
        n60_xtc_design_model(&o, &g, b.data(), b.size(), nullptr);
        CHECKF(std::memcmp(a.data(), b.data(), a.size() * sizeof(float)) == 0, "deterministic at %.0f", fs);
        o.strength = 0.0;
        n60_xtc_design_model(&o, &g, a.data(), a.size(), nullptr);
        double err = 0.0;
        for (uint32_t f = 0; f < 4; ++f) {
            for (uint32_t i = 0; i < o.tap_count; ++i) {
                const double want = ((f == 0 || f == 3) && i == o.tap_count / 2) ? 1.0 : 0.0;
                err = std::fmax(err, std::fabs(a[f * o.tap_count + i] - want));
            }
        }
        CHECKF(err < 1e-6, "strength 0 is not a pure delay at %.0f (err %g)", fs, err);
    }
}

// Measured mode: a measured plant equal to the model (any level, any common delay) gives the model's separation; a
// plant whose speakers were trimmed to their own onsets (relative timing lost) does not (G3).
static void testMeasuredMode() {
    for (double fs : kRates) {
        n60_xtc_options o;
        n60_xtc_geometry g;
        n60_xtc_defaults(fs, &o);
        n60_xtc_geometry_symmetric(30.0, 2.0, &g);
        const Plant ref = freeField(g, fs, static_cast<size_t>(0.02 * fs) + 2 * kSincHalf, kSincHalf + 2.0, 1.0);
        Buf model(4u * o.tap_count), meas(4u * o.tap_count);
        n60_xtc_info mi, si;
        mi.struct_size = sizeof(n60_xtc_info);
        si.struct_size = sizeof(n60_xtc_info);
        n60_xtc_design_model(&o, &g, model.data(), model.size(), &mi);
        const Plant cap = freeField(g, fs, static_cast<size_t>(0.03 * fs), 0.005 * fs, 0.01);
        const n60_xtc_responses r = responsesOf(cap);
        CHECKF(n60_xtc_design_measured(&o, &r, meas.data(), meas.size(), &si) == N60_XTC_OK, "measured at %.0f", fs);
        CHECKF(si.onset_frames > 0, "onset removed");
        const double sm = separationDb(ref, model, o.tap_count, fs);
        const double ss = separationDb(cap, meas, o.tap_count, fs);
        CHECKF(std::fabs(sm - ss) < 1.0, "measured %.2f vs model %.2f at %.0f", ss, sm, fs);
        // The capture level does not change the filters (one broadband level calibration, beta unchanged).
        const Plant loud = freeField(g, fs, static_cast<size_t>(0.03 * fs), 0.005 * fs, 1.0);
        const n60_xtc_responses rl = responsesOf(loud);
        Buf measLoud(4u * o.tap_count);
        n60_xtc_info li;
        li.struct_size = sizeof(n60_xtc_info);
        n60_xtc_design_measured(&o, &rl, measLoud.data(), measLoud.size(), &li);
        double diff = 0.0, peak = 0.0;
        for (size_t i = 0; i < meas.size(); ++i) {
            diff = std::fmax(diff, std::fabs(meas[i] - measLoud[i]));
            peak = std::fmax(peak, std::fabs(measLoud[i]));
        }
        CHECKF(diff <= 1e-4 * peak, "filters follow the capture level (%g of %g)", diff, peak);
        CHECKF(li.regularisation == si.regularisation, "beta follows the capture level");
        // Trim the right speaker's column by 0.5 ms, as a per-speaker onset cut would.
        Plant cut = cap;
        const size_t shift = static_cast<size_t>(0.0005 * fs);
        for (int e = 0; e < 2; ++e) {
            Buf &h = cut.h[e][1];
            for (size_t i = 0; i + shift < h.size(); ++i) h[i] = h[i + shift];
        }
        const n60_xtc_responses rc = responsesOf(cut);
        n60_xtc_design_measured(&o, &rc, meas.data(), meas.size(), nullptr);
        const double sCut = separationDb(cap, meas, o.tap_count, fs);
        CHECKF(sCut < ss - 6.0, "trimmed columns still separate %.2f dB (full %.2f)", sCut, ss);
    }
}

static void testRefusals() {
    n60_xtc_options o;
    n60_xtc_geometry g;
    CHECKF(n60_xtc_defaults(22050.0, &o) == N60_XTC_ERR_RATE, "low rate");
    CHECKF(n60_xtc_defaults(400000.0, &o) == N60_XTC_ERR_RATE, "high rate");
    CHECKF(n60_xtc_defaults(48000.0, nullptr) == N60_XTC_ERR_ARGUMENT, "null");
    n60_xtc_defaults(48000.0, &o);
    n60_xtc_geometry_symmetric(30.0, 2.0, &g);
    Buf f(4u * o.tap_count);
    n60_xtc_options bad = o;
    bad.tap_count = 3000;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_ERR_TAPS, "taps not pow2");
    bad = o;
    bad.regularisation = 0.0;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_ERR_ARGUMENT, "beta 0");
    bad.regularisation = 1e-300;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_ERR_ARGUMENT, "beta below the floor");
    bad.regularisation = N60_XTC_MIN_REGULARISATION;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_OK, "beta at the floor");
    bad.regularisation = 101.0;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_ERR_ARGUMENT, "beta above the ceiling");
    bad.regularisation = N60_XTC_MAX_REGULARISATION;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_OK, "beta at the ceiling");
    bad.regularisation = std::nan("");
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_ERR_ARGUMENT, "beta NaN");
    n60_xtc_info shortInfo;
    std::memset(&shortInfo, 0, sizeof shortInfo);
    shortInfo.struct_size = 8;
    CHECKF(n60_xtc_design_model(&o, &g, f.data(), f.size(), &shortInfo) == N60_XTC_ERR_ARGUMENT, "short info refused");
    CHECKF(shortInfo.tap_count == 0, "short info untouched");
    bad = o;
    bad.strength = 1.5;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_ERR_ARGUMENT, "strength");
    bad = o;
    bad.struct_size = 8;
    CHECKF(n60_xtc_design_model(&bad, &g, f.data(), f.size(), nullptr) == N60_XTC_ERR_ARGUMENT, "short struct");
    CHECKF(n60_xtc_design_model(&o, &g, f.data(), f.size() - 1, nullptr) == N60_XTC_ERR_CAPACITY, "capacity");
    n60_xtc_geometry gb = g;
    gb.left_y_m = -1.0;
    CHECKF(n60_xtc_design_model(&o, &gb, f.data(), f.size(), nullptr) == N60_XTC_ERR_GEOMETRY, "behind");
    gb = g;
    gb.left_x_m = 2.0;
    CHECKF(n60_xtc_design_model(&o, &gb, f.data(), f.size(), nullptr) == N60_XTC_ERR_GEOMETRY, "swapped");
    gb = g;
    gb.ear_spacing_m = 1.0;
    CHECKF(n60_xtc_design_model(&o, &gb, f.data(), f.size(), nullptr) == N60_XTC_ERR_GEOMETRY, "ear spacing");
    CHECKF(n60_xtc_geometry_symmetric(95.0, 2.0, &g) == N60_XTC_ERR_GEOMETRY, "angle");
    Buf zero(1000, 0.0f);
    n60_xtc_responses r;
    std::memset(&r, 0, sizeof r);
    r.struct_size = sizeof r;
    r.length = 1000;
    r.left_speaker_left_ear = r.left_speaker_right_ear = r.right_speaker_left_ear = r.right_speaker_right_ear = zero.data();
    CHECKF(n60_xtc_design_measured(&o, &r, f.data(), f.size(), nullptr) == N60_XTC_ERR_UNUSABLE, "silent");
    r.right_speaker_right_ear = nullptr;
    CHECKF(n60_xtc_design_measured(&o, &r, f.data(), f.size(), nullptr) == N60_XTC_ERR_ARGUMENT, "null response");
}

int main() {
    testAbi();
    testSeparationAtRates();
    testConstantRegularisation();
    testHeadroom();
    testDeterminismAndStrengthZero();
    testMeasuredMode();
    testRefusals();
    if (failures == 0) std::printf("xtc ok\n");
    return failures == 0 ? 0 : 1;
}
