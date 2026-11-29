// E8 S15: measured alignment of two adjacent ways (n60/xover.h, ABI v6). Offline, double precision, no Apple frameworks.
//
// Derivation (see the header): the sum A + s g B e^{-jwt} has power |A|^2 + |gB|^2 + 2 s Re(A conj(gB) e^{jwt}); the
// delay and polarity that maximise the Hann-weighted band sum of the cross term make the ways add coherently. The cross
// term is the cross-spectrum used in time-delay estimation by generalised cross-correlation (Knapp and Carter, 1976),
// here evaluated directly in the frequency domain on a fixed log grid. Level is matched at the corner first.
#include "n60/xover.h"

#include <cmath>
#include <complex>

namespace {

constexpr double kPi = 3.14159265358979323846;
using Complex = std::complex<double>;
constexpr uint32_t kBand = 64;
constexpr double kFloorDb = -300.0;

bool validResponse(const n60_xover_align_response *r) {
    if (!r || r->count < 4 || !r->freq_hz || !r->mag_db || !r->phase_rad || !std::isfinite(r->arrival_seconds)) return false;
    for (uint32_t i = 0; i < r->count; i++) {
        if (!std::isfinite(r->freq_hz[i]) || !std::isfinite(r->mag_db[i]) || !std::isfinite(r->phase_rad[i])) return false;
        if (r->freq_hz[i] <= 0.0 || (i > 0 && r->freq_hz[i] <= r->freq_hz[i - 1])) return false;
    }
    return true;
}

// Complex response at hz with the arrival delay restored; false when hz is outside the grid.
bool evalAt(const n60_xover_align_response &r, double hz, Complex &out) {
    if (hz < r.freq_hz[0] || hz > r.freq_hz[r.count - 1]) return false;
    uint32_t lo = 0, hi = r.count - 1;
    while (hi - lo > 1) {
        const uint32_t mid = (lo + hi) / 2;
        if (r.freq_hz[mid] <= hz) lo = mid; else hi = mid;
    }
    const double t = (hz - r.freq_hz[lo]) / (r.freq_hz[hi] - r.freq_hz[lo]);
    const double db = r.mag_db[lo] + t * (r.mag_db[hi] - r.mag_db[lo]);
    const double ph = r.phase_rad[lo] + t * (r.phase_rad[hi] - r.phase_rad[lo]) - 2.0 * kPi * hz * r.arrival_seconds;
    out = std::polar(std::pow(10.0, db / 20.0), ph);
    return true;
}

struct Band {
    double hz[kBand];
    double weight[kBand];
    Complex a[kBand], b[kBand];
    bool ok[kBand];
    uint32_t valid = 0;
};

Band makeBand(const n60_xover_align_response &a, const n60_xover_align_response &b, double corner, double octaves) {
    Band band;
    for (uint32_t k = 0; k < kBand; k++) {
        const double x = static_cast<double>(k) / (kBand - 1);
        band.hz[k] = corner * std::pow(2.0, (x - 0.5) * octaves);
        const double h = std::sin(kPi * x);
        band.weight[k] = h * h;
        band.ok[k] = evalAt(a, band.hz[k], band.a[k]) && evalAt(b, band.hz[k], band.b[k]);
        if (band.ok[k]) band.valid++;
    }
    return band;
}

// Normalised cross term for B delayed by tau (positive) with polarity sign, trim gain already in b.
double crossTerm(const Band &band, double tau, double norm, const Complex *b) {
    double sum = 0.0;
    for (uint32_t k = 0; k < kBand; k++) {
        if (!band.ok[k]) continue;
        const Complex x = band.a[k] * std::conj(b[k]) * std::polar(1.0, 2.0 * kPi * band.hz[k] * tau);
        sum += band.weight[k] * x.real();
    }
    return sum / norm;
}

double notchOf(const Band &band, double delayA, double delayB, double sign, double gain) {
    double worst = 0.0;
    for (uint32_t k = 0; k < kBand; k++) {
        if (!band.ok[k]) continue;
        const Complex a = band.a[k] * std::polar(1.0, -2.0 * kPi * band.hz[k] * delayA);
        const Complex b = band.b[k] * (sign * gain) * std::polar(1.0, -2.0 * kPi * band.hz[k] * delayB);
        const double incoherent = std::norm(a) + std::norm(b);
        const double sum = std::norm(a + b);
        if (incoherent <= 0.0) continue;
        const double depth = 10.0 * std::log10(incoherent / std::fmax(sum, 1.0e-30));
        if (depth > worst) worst = depth;
    }
    return worst;
}

} // namespace

int n60_xover_align_design(const n60_xover_align_response *lower, const n60_xover_align_response *upper,
                           const n60_xover_align_params *params, n60_xover_align_result *result) {
    if (!params || !result || params->struct_size < sizeof(n60_xover_align_params) || !validResponse(lower) ||
        !validResponse(upper) || !(params->corner_hz >= 1.0) || !(params->corner_hz <= 1.0e6) || !std::isfinite(params->max_delay_seconds) ||
        !std::isfinite(params->band_octaves) || !std::isfinite(params->max_trim_db) || !std::isfinite(params->min_coherence))
        return N60_XOVER_ERR_ARGUMENT;
    const double octaves = params->band_octaves > 0.0 ? params->band_octaves : 2.0;
    const double maxDelay = params->max_delay_seconds > 0.0 ? params->max_delay_seconds : 0.005;
    const double maxTrim = params->max_trim_db > 0.0 ? params->max_trim_db : 12.0;
    const double minCoherence = params->min_coherence > 0.0 ? params->min_coherence : 0.5;
    if (octaves > 4.0 || maxDelay > 0.1) return N60_XOVER_ERR_ARGUMENT;

    const Band band = makeBand(*lower, *upper, params->corner_hz, octaves);
    if (band.valid < 24) return N60_XOVER_ERR_ALIGN_BAND;
    *result = n60_xover_align_result{};
    result->band_points = band.valid;

    // Level: mean dB difference within a sixth of an octave of the corner (16 fixed points).
    double diff = 0.0;
    uint32_t n = 0;
    for (uint32_t k = 0; k < 16; k++) {
        const double hz = params->corner_hz * std::pow(2.0, (static_cast<double>(k) / 15.0 - 0.5) / 3.0);
        Complex ca, cb;
        if (!evalAt(*lower, hz, ca) || !evalAt(*upper, hz, cb)) continue;
        diff += 20.0 * std::log10(std::fmax(std::abs(ca), 1.0e-30) / std::fmax(std::abs(cb), 1.0e-30));
        n++;
    }
    if (n < 8) return N60_XOVER_ERR_ALIGN_BAND;
    double trim = diff / n;
    if (trim > maxTrim) { trim = maxTrim; result->trim_clamped = 1; }
    if (trim < -maxTrim) { trim = -maxTrim; result->trim_clamped = 1; }
    result->trim_b_db = trim;
    const double gain = std::pow(10.0, trim / 20.0);

    // Normalisation uses the trimmed upper way; the "before" figure uses the installed one.
    Complex bTrim[kBand], bOrig[kBand];
    double normTrim = 0.0, normOrig = 0.0;
    for (uint32_t k = 0; k < kBand; k++) {
        bOrig[k] = band.b[k];
        bTrim[k] = band.b[k] * gain;
        if (!band.ok[k]) continue;
        normTrim += band.weight[k] * std::abs(band.a[k]) * std::abs(bTrim[k]);
        normOrig += band.weight[k] * std::abs(band.a[k]) * std::abs(bOrig[k]);
    }
    if (!(normTrim > 1.0e-30) || !(normOrig > 1.0e-30)) return N60_XOVER_ERR_ALIGN_COHERENCE;
    result->coherence_before = crossTerm(band, 0.0, normOrig, bOrig);

    // Delay search over [-maxDelay, maxDelay] on a grid finer than 1/32 of the band's top period.
    const double topHz = params->corner_hz * std::pow(2.0, 0.5 * octaves);
    double dt = 1.0 / (32.0 * topHz);
    if (dt > 1.0e-5) dt = 1.0e-5;
    if (dt < 1.0e-6) dt = 1.0e-6;
    const long steps = static_cast<long>(std::ceil(maxDelay / dt));
    const long total = 2 * steps + 1;
    constexpr double kInvertPenalty = 0.02; // prefer the installed polarity when the fits are nearly equal
    // Score of index i: best of non-inverted (R) and inverted (-R - penalty).
    auto score = [&](double r, bool &inverted) {
        const double plain = r, flipped = -r - kInvertPenalty;
        inverted = flipped > plain;
        return inverted ? flipped : plain;
    };
    long bestIndex = -1;
    double bestScore = -1.0e30, secondScore = -1.0e30;
    const long separation = static_cast<long>(std::ceil(0.4 / (params->corner_hz * dt)));
    // Two passes: the best score, then the best local maximum at least `separation` steps from it.
    double prev = 0.0, cur = 0.0, next = 0.0;
    auto rAt = [&](long i) { return crossTerm(band, static_cast<double>(i - steps) * dt, normTrim, bTrim); };
    bool inv = false;
    for (long i = 0; i < total; i++) {
        const double r = rAt(i);
        const double s = score(r, inv);
        if (s > bestScore) { bestScore = s; bestIndex = i; }
    }
    for (long i = 0; i < total; i++) {
        if (i > bestIndex - separation && i < bestIndex + separation) continue;
        cur = score(rAt(i), inv);
        prev = i > 0 ? score(rAt(i - 1), inv) : -1.0e30;
        next = i + 1 < total ? score(rAt(i + 1), inv) : -1.0e30;
        if (cur >= prev && cur >= next && cur > secondScore) secondScore = cur;
    }
    if (bestScore < minCoherence) return N60_XOVER_ERR_ALIGN_COHERENCE;
    if (secondScore > 0.0 && secondScore >= 0.9 * bestScore) return N60_XOVER_ERR_ALIGN_AMBIGUOUS;

    // Parabolic refinement through the best three points.
    double tau = static_cast<double>(bestIndex - steps) * dt;
    bool invertBest = false;
    const double rBest = rAt(bestIndex);
    score(rBest, invertBest);
    if (bestIndex > 0 && bestIndex + 1 < total) {
        const double sign = invertBest ? -1.0 : 1.0;
        const double y0 = sign * rAt(bestIndex - 1), y1 = sign * rBest, y2 = sign * rAt(bestIndex + 1);
        const double denom = y0 - 2.0 * y1 + y2;
        if (denom < -1.0e-12) {
            double offset = 0.5 * (y0 - y2) / denom;
            if (offset > 1.0) offset = 1.0;
            if (offset < -1.0) offset = -1.0;
            tau += offset * dt;
        }
    }
    const double refined = crossTerm(band, tau, normTrim, bTrim);
    result->coherence_after = invertBest ? -refined : refined;
    result->invert_b = invertBest ? 1u : 0u;
    if (tau >= 0.0) result->delay_b_seconds = tau; else result->delay_a_seconds = -tau;
    // The notch is reported over the octave around the corner, whatever band the search used.
    const Band octave = makeBand(*lower, *upper, params->corner_hz, 1.0);
    result->notch_before_db = notchOf(octave, 0.0, 0.0, 1.0, 1.0);
    result->notch_after_db = notchOf(octave, result->delay_a_seconds, result->delay_b_seconds, invertBest ? -1.0 : 1.0, gain);
    return N60_XOVER_OK;
}

int n60_xover_align_sum(const n60_xover_align_response *lower, const n60_xover_align_response *upper, double delay_a_seconds,
                        double delay_b_seconds, uint32_t invert_b, double trim_b_db, const double *hz, uint32_t count,
                        double *mag_db, double *phase_rad) {
    if (!validResponse(lower) || !validResponse(upper) || !hz || !mag_db || !phase_rad || !std::isfinite(delay_a_seconds) ||
        !std::isfinite(delay_b_seconds) || !std::isfinite(trim_b_db) || std::fabs(trim_b_db) > 200.0)
        return N60_XOVER_ERR_ARGUMENT;
    const double gain = std::pow(10.0, trim_b_db / 20.0) * (invert_b ? -1.0 : 1.0);
    for (uint32_t i = 0; i < count; i++) {
        Complex a, b;
        if (!(hz[i] > 0.0) || !evalAt(*lower, hz[i], a) || !evalAt(*upper, hz[i], b)) {
            mag_db[i] = kFloorDb;
            phase_rad[i] = 0.0;
            continue;
        }
        a *= std::polar(1.0, -2.0 * kPi * hz[i] * delay_a_seconds);
        b *= gain * std::polar(1.0, -2.0 * kPi * hz[i] * delay_b_seconds);
        const Complex sum = a + b;
        mag_db[i] = 20.0 * std::log10(std::fmax(std::abs(sum), 1.0e-15));
        phase_rad[i] = std::arg(sum);
    }
    return N60_XOVER_OK;
}

int n60_xover_align_notch_db(const n60_xover_align_response *lower, const n60_xover_align_response *upper, double delay_a_seconds,
                             double delay_b_seconds, uint32_t invert_b, double trim_b_db, double corner_hz, double band_octaves,
                             double *notch_db) {
    if (!validResponse(lower) || !validResponse(upper) || !notch_db || !(corner_hz >= 1.0) || !(corner_hz <= 1.0e6) ||
        !std::isfinite(delay_a_seconds) || !std::isfinite(delay_b_seconds) || !std::isfinite(trim_b_db) ||
        std::fabs(trim_b_db) > 200.0 || !std::isfinite(band_octaves))
        return N60_XOVER_ERR_ARGUMENT;
    const Band band = makeBand(*lower, *upper, corner_hz, band_octaves > 0.0 ? band_octaves : 1.0);
    if (band.valid < 24) return N60_XOVER_ERR_ALIGN_BAND;
    *notch_db = notchOf(band, delay_a_seconds, delay_b_seconds, invert_b ? -1.0 : 1.0, std::pow(10.0, trim_b_db / 20.0));
    return N60_XOVER_OK;
}

int n60_xover_align_verify(const double *hz, const double *predicted_db, const double *measured_db, uint32_t count,
                           const double *corners_hz, uint32_t corner_count, double tolerance_db, double band_octaves,
                           n60_xover_align_corner_verdict *verdicts) {
    if (!hz || !predicted_db || !measured_db || !corners_hz || !verdicts || corner_count == 0 ||
        corner_count > N60_XOVER_ALIGN_MAX_CORNERS || count < 3 || !std::isfinite(tolerance_db) || !std::isfinite(band_octaves))
        return N60_XOVER_ERR_ARGUMENT;
    const double tolerance = tolerance_db > 0.0 ? tolerance_db : 1.5;
    const double half = 0.5 * (band_octaves > 0.0 ? band_octaves : 1.0);
    for (uint32_t c = 0; c < corner_count; c++) {
        if (!(corners_hz[c] > 0.0)) return N60_XOVER_ERR_ARGUMENT;
        const double lo = corners_hz[c] * std::pow(2.0, -half), hi = corners_hz[c] * std::pow(2.0, half);
        n60_xover_align_corner_verdict v{};
        v.corner_hz = corners_hz[c];
        double sum = 0.0;
        for (uint32_t i = 0; i < count; i++) {
            if (!std::isfinite(hz[i])) return N60_XOVER_ERR_ARGUMENT;
            if (hz[i] < lo || hz[i] > hi) continue;
            if (!std::isfinite(predicted_db[i]) || !std::isfinite(measured_db[i])) return N60_XOVER_ERR_ARGUMENT;
            const double d = measured_db[i] - predicted_db[i];
            sum += d;
            if (std::fabs(d) > v.max_abs_deviation_db) v.max_abs_deviation_db = std::fabs(d);
            v.points++;
        }
        if (v.points < 3) return N60_XOVER_ERR_ALIGN_BAND;
        v.mean_deviation_db = sum / v.points;
        v.pass = v.max_abs_deviation_db <= tolerance ? 1u : 0u;
        verdicts[c] = v;
    }
    return N60_XOVER_OK;
}
