// Ambient-compensation and conversation-unmasking maths (E21 S15 part 3f, gap G105; measure ABI v16).
//
// What the shell's AmbientCompensation.swift, AmbientUnmaskOverlay.swift, ConversationUnmasking.swift and
// ConversationUnmaskingInputs.swift used to compute (E4 S30). Swift now gathers the band levels, calls these and shows
// or publishes the result. The loops keep the Swift evaluation order, so results match the old Swift to the last bit
// or two. Sources and the exact rules are in n60/measure.h: ANSI S3.5-1997 band importance and audibility,
// Houtgast and Steeneken (1985) envelope modulation, the RBJ cookbook peaking filter.
//
// Threading and memory: control plane only (main or worker thread, never the audio callback). Nothing here allocates
// (fixed arrays of at most 33 x 18 doubles on the stack), locks or keeps state. Deterministic.
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>

#include "n60/measure.h"

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kBands = N60_MEASURE_SII_BANDS;
constexpr double kCentres[kBands] = {200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000};
constexpr double kRawImportance[kBands] = {0.0095, 0.0150, 0.0289, 0.0440, 0.0578, 0.0653, 0.0711, 0.0818, 0.0844,
                                           0.0882, 0.0898, 0.0868, 0.0844, 0.0771, 0.0527, 0.0364, 0.0185};
constexpr uint32_t kPoints = 2 * kBands - 1;

void importance(double *out) {
    double sum = 0;
    for (uint32_t i = 0; i < kBands; ++i) sum += kRawImportance[i];
    for (uint32_t i = 0; i < kBands; ++i) out[i] = kRawImportance[i] / sum;
}

double audibility(double snr) { return std::min(std::max((snr + 15) / 30, 0.0), 1.0); }

double siiOf(const double *speech, const double *music, const double *cuts, const double *noise, const double *weights) {
    double total = 0;
    for (uint32_t i = 0; i < kBands; ++i) {
        double masker = music[i] - cuts[i];
        if (noise != nullptr) masker = 10 * std::log10(std::pow(10.0, masker / 10) + std::pow(10.0, noise[i] / 10));
        total += weights[i] * audibility(speech[i] - masker);
    }
    return total;
}

double musicPower(const double *music, double lowMusic, const double *cuts) {
    double p = std::pow(10.0, lowMusic / 10);
    for (uint32_t i = 0; i < kBands; ++i) p += std::pow(10.0, (music[i] - cuts[i]) / 10);
    return p;
}

double powerDB(double power) { return 10 * std::log10(std::max(power, 1e-20)); }

double sectionQ() { return 1.0 / (std::pow(2.0, 1.0 / 6.0) - std::pow(2.0, -1.0 / 6.0)); }

double peakingDB(double centre, double gain, double f, double rate) {
    if (gain == 0 || !(centre < rate * 0.5)) return 0;
    const double a = std::pow(10.0, gain / 40);
    const double w0 = 2 * kPi * centre / rate;
    const double alpha = std::sin(w0) / (2 * sectionQ());
    const double cw = std::cos(w0);
    const double b0 = 1 + alpha * a, b1 = -2 * cw, b2 = 1 - alpha * a;
    const double a0 = 1 + alpha / a, a1 = -2 * cw, a2 = 1 - alpha / a;
    const double w = 2 * kPi * f / rate;
    const double c1 = std::cos(w), s1 = std::sin(w), c2 = std::cos(2 * w), s2 = std::sin(2 * w);
    const double nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2);
    const double dr = a0 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2);
    return 10 * std::log10((nr * nr + ni * ni) / (dr * dr + di * di));
}

double responseDB(const double *gains, double f, double rate) {
    double total = 0;
    for (uint32_t i = 0; i < kBands; ++i) {
        if (gains[i] != 0) total += peakingDB(kCentres[i], gains[i], f, rate);
    }
    return total;
}

double minimumResponse(const double *gains, double rate) {
    const double high = rate * N60_MEASURE_UNMASK_HIGHEST_SECTION_FRACTION;
    double worst = 0;
    for (int k = 0; k < 512; ++k) {
        const double f = 20.0 * std::pow(high / 20.0, static_cast<double>(k) / 511.0);
        worst = std::min(worst, responseDB(gains, f, rate));
    }
    return worst;
}

// Gauss-Jordan elimination with partial pivoting on an m x (m + 1) augmented matrix (row stride kBands + 1); false
// when a pivot is at or below 1e-12.
bool solve(double (*a)[kBands + 1], uint32_t m, double *out) {
    for (uint32_t col = 0; col < m; ++col) {
        uint32_t pivot = col;
        for (uint32_t r = col + 1; r < m; ++r) {
            if (std::fabs(a[r][col]) > std::fabs(a[pivot][col])) pivot = r;
        }
        if (!(std::fabs(a[pivot][col]) > 1e-12)) return false;
        if (pivot != col) {
            for (uint32_t c = 0; c <= m; ++c) std::swap(a[col][c], a[pivot][c]);
        }
        for (uint32_t r = 0; r < m; ++r) {
            if (r == col) continue;
            const double factor = a[r][col] / a[col][col];
            if (factor == 0) continue;
            for (uint32_t c = col; c <= m; ++c) a[r][c] -= factor * a[col][c];
        }
    }
    for (uint32_t i = 0; i < m; ++i) out[i] = a[i][m] / a[i][i];
    return true;
}

bool validPlan(const double *cuts) {
    if (cuts == nullptr) return false;
    for (uint32_t i = 0; i < kBands; ++i) {
        if (!std::isfinite(cuts[i]) || cuts[i] < 0 || cuts[i] > N60_MEASURE_UNMASK_MAX_PLANNED_CUT_DB) return false;
    }
    return true;
}

}  // namespace

extern "C" {

void n60_measure_sii_centres(double *out17) {
    if (out17 == nullptr) return;
    for (uint32_t i = 0; i < kBands; ++i) out17[i] = kCentres[i];
}

void n60_measure_sii_importance(double *out17) {
    if (out17 != nullptr) importance(out17);
}

double n60_measure_sii_audibility(double snr_db) { return audibility(snr_db); }

double n60_measure_sii(const double *speech_db, const double *music_db, const double *cuts_db, const double *noise_db) {
    if (speech_db == nullptr || music_db == nullptr || cuts_db == nullptr) return 0;
    double weights[kBands];
    importance(weights);
    return siiOf(speech_db, music_db, cuts_db, noise_db, weights);
}

uint64_t n60_measure_speech_envelope(const float *samples, uint64_t count, double sample_rate, double envelope_rate_hz,
                                     double *out, uint64_t capacity) {
    if (!(sample_rate > 0) || !(envelope_rate_hz > 0) || samples == nullptr) return 0;
    const double ratio = sample_rate / envelope_rate_hz;
    if (!std::isfinite(ratio) || ratio > 1.0e15) return 0; /* bounded before the integer cast */
    const uint64_t block = ratio >= 1 ? static_cast<uint64_t>(ratio) : 1;
    const uint64_t blocks = count / block;
    if (out == nullptr) return blocks;
    const uint64_t written = std::min(blocks, capacity);
    for (uint64_t b = 0; b < written; ++b) {
        const float *x = samples + b * block;
        double acc = 0;
        for (uint64_t j = 0; j < block; ++j) acc += static_cast<double>(x[j]) * static_cast<double>(x[j]);
        out[b] = std::sqrt(acc / static_cast<double>(block));
    }
    return blocks;
}

double n60_measure_speech_confidence(const double *envelope, uint64_t count, double envelope_rate_hz) {
    if (envelope == nullptr || !(envelope_rate_hz >= 64) || !(envelope_rate_hz <= 1.0e15)) return 0;
    if (count < static_cast<uint64_t>(2 * envelope_rate_hz)) return 0;
    double sum = 0;
    for (uint64_t n = 0; n < count; ++n) {
        if (!std::isfinite(envelope[n])) return 0;
        sum += envelope[n];
    }
    const double mean = sum / static_cast<double>(count);
    if (!(mean > 1e-9)) return 0;
    double speechPower = 0;
    double totalPower = 0;
    const double nn = static_cast<double>(count);
    for (double f = 0.5; f <= 32; f += 0.5) {
        const double w = 2 * kPi * f / envelope_rate_hz;
        double re = 0, im = 0;
        for (uint64_t n = 0; n < count; ++n) {
            const double v = envelope[n] / mean - 1;
            re += v * std::cos(w * static_cast<double>(n));
            im -= v * std::sin(w * static_cast<double>(n));
        }
        const double p = (re * re + im * im) / (nn * nn);
        totalPower += p;
        if (f >= 2 && f <= 8) speechPower += p;
    }
    if (!(totalPower > 1e-12)) return 0;
    const double ratio = speechPower / totalPower;
    double squares = 0;
    for (uint64_t n = 0; n < count; ++n) {
        const double v = envelope[n] / mean - 1;
        squares += v * v;
    }
    const double depth = std::sqrt(squares / nn);
    const double ratioTerm = std::min(std::max((ratio - 0.35) / 0.4, 0.0), 1.0);
    const double depthTerm = std::min(std::max((depth - 0.15) / 0.35, 0.0), 1.0);
    return ratioTerm * depthTerm;
}

int32_t n60_measure_unmask_plan(const n60_measure_unmask_config *config, const double *speech_db, const double *music_db,
                                double low_music_db, double speech_confidence, const double *noise_db,
                                n60_measure_unmask_plan_result *out) {
    if (config == nullptr || speech_db == nullptr || music_db == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (config->struct_size < sizeof(n60_measure_unmask_config) || out->struct_size < sizeof(n60_measure_unmask_plan_result)) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    if (!std::isfinite(low_music_db) || !std::isfinite(speech_confidence)) return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t i = 0; i < kBands; ++i) {
        if (!std::isfinite(speech_db[i]) || !std::isfinite(music_db[i])) return N60_MEASURE_ERR_ARGUMENT;
        if (noise_db != nullptr && !std::isfinite(noise_db[i])) return N60_MEASURE_ERR_ARGUMENT;
    }
    const double step = config->step_db;
    if (!std::isfinite(step) || !(step > 0)) return N60_MEASURE_ERR_ARGUMENT;
    double weights[kBands];
    importance(weights);
    double cuts[kBands] = {};
    const double before = siiOf(speech_db, music_db, cuts, noise_db, weights);
    out->sii_before = before;
    if (!(speech_confidence >= config->min_speech_confidence)) {
        std::fill(out->cuts_db, out->cuts_db + kBands, 0.0);
        out->sii_after = before;
        out->overall_change_db = 0;
        return N60_MEASURE_OK;
    }
    const double base = musicPower(music_db, low_music_db, cuts);
    for (;;) {
        int best = -1;
        double bestGain = 1e-9;
        const double current = siiOf(speech_db, music_db, cuts, noise_db, weights);
        for (uint32_t i = 0; i < kBands; ++i) {
            if (!(kCentres[i] >= config->untouched_below_hz)) continue;
            if (!(cuts[i] + step <= config->max_band_cut_db + 1e-9)) continue;
            double share = 1;
            if (noise_db != nullptr) {
                const double music = std::pow(10.0, (music_db[i] - cuts[i]) / 10);
                share = music / (music + std::pow(10.0, noise_db[i] / 10));
            }
            if (!(share >= config->min_music_masker_share)) continue;
            double trial[kBands];
            std::copy(cuts, cuts + kBands, trial);
            trial[i] += step;
            if (10 * std::log10(musicPower(music_db, low_music_db, trial) / base) < -config->max_overall_cut_db) continue;
            const double gain = siiOf(speech_db, music_db, trial, noise_db, weights) - current;
            if (gain > bestGain) {
                bestGain = gain;
                best = static_cast<int>(i);
            }
        }
        if (best < 0) break;
        cuts[best] += step;
    }
    std::copy(cuts, cuts + kBands, out->cuts_db);
    out->sii_after = siiOf(speech_db, music_db, cuts, noise_db, weights);
    out->overall_change_db = 10 * std::log10(musicPower(music_db, low_music_db, cuts) / base);
    return N60_MEASURE_OK;
}

double n60_measure_unmask_overall_db(const double *music_db, double low_music_db, const double *cuts_db) {
    if (music_db == nullptr || cuts_db == nullptr) return 0;
    const double zero[kBands] = {};
    return 10 * std::log10(musicPower(music_db, low_music_db, cuts_db) / musicPower(music_db, low_music_db, zero));
}

void n60_measure_unmask_rate_limit(const double *previous, const double *target, uint32_t count, double attack_db,
                                   double release_db, double *out) {
    if (previous == nullptr || target == nullptr || out == nullptr) return;
    for (uint32_t i = 0; i < count; ++i) {
        const double p = previous[i], t = target[i];
        out[i] = t > p ? std::min(t, p + attack_db) : std::max(t, p - release_db);
    }
}

int32_t n60_measure_sii_aggregate(const double *lower_hz, const double *upper_hz, const double *level_db, uint64_t count,
                                  double *band_db_out17, double *outside_db) {
    if (count == 0 || lower_hz == nullptr || upper_hz == nullptr || level_db == nullptr || band_db_out17 == nullptr ||
        outside_db == nullptr) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    for (uint64_t b = 0; b < count; ++b) {
        if (!std::isfinite(level_db[b]) || !(lower_hz[b] > 0) || !(upper_hz[b] > lower_hz[b])) return N60_MEASURE_ERR_ARGUMENT;
    }
    const double half = std::pow(2.0, 1.0 / 6.0);
    double inBands[kBands] = {};
    double coverage[kBands] = {};
    double total = 0;
    for (uint64_t b = 0; b < count; ++b) {
        const double power = std::pow(10.0, level_db[b] / 10);
        total += power;
        const double width = std::log(upper_hz[b] / lower_hz[b]);
        for (uint32_t j = 0; j < kBands; ++j) {
            const double low = std::max(lower_hz[b], kCentres[j] / half);
            const double high = std::min(upper_hz[b], kCentres[j] * half);
            if (!(high > low)) continue;
            inBands[j] += power * std::log(high / low) / width;
            coverage[j] += std::log(high / low);
        }
    }
    const double bandWidth = std::log(half * half);
    for (uint32_t j = 0; j < kBands; ++j) {
        if (!(coverage[j] >= 0.98 * bandWidth)) return N60_MEASURE_ERR_SIZE;
    }
    double inside = 0;
    for (uint32_t j = 0; j < kBands; ++j) inside += inBands[j];
    for (uint32_t j = 0; j < kBands; ++j) band_db_out17[j] = powerDB(inBands[j]);
    *outside_db = powerDB(std::max(total - inside, 0.0));
    return N60_MEASURE_OK;
}

void n60_measure_unmask_speech_levels(const double *residual_db, const double *baseline_db, double floor_below_db,
                                      double *out17) {
    if (residual_db == nullptr || baseline_db == nullptr || out17 == nullptr) return;
    const double floor = std::pow(10.0, -floor_below_db / 10);
    for (uint32_t i = 0; i < kBands; ++i) {
        const double baseline = std::pow(10.0, baseline_db[i] / 10);
        const double residual = std::pow(10.0, residual_db[i] / 10);
        out17[i] = powerDB(std::max(residual - baseline, baseline * floor));
    }
}

double n60_measure_unmask_section_q(void) { return sectionQ(); }

double n60_measure_unmask_peaking_db(double centre_hz, double gain_db, double hz, double sample_rate) {
    return peakingDB(centre_hz, gain_db, hz, sample_rate);
}

double n60_measure_unmask_response_db(const double *gains_db17, double hz, double sample_rate) {
    return gains_db17 == nullptr ? 0 : responseDB(gains_db17, hz, sample_rate);
}

double n60_measure_unmask_minimum_response_db(const double *gains_db17, double sample_rate) {
    return gains_db17 == nullptr ? 0 : minimumResponse(gains_db17, sample_rate);
}

int32_t n60_measure_unmask_section_gains(const double *planned_cuts_db17, double sample_rate, double *gains_db_out17) {
    if (!validPlan(planned_cuts_db17) || gains_db_out17 == nullptr || !std::isfinite(sample_rate) || !(sample_rate > 0)) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    const double *cuts = planned_cuts_db17;
    const double minGain = N60_MEASURE_UNMASK_MIN_SECTION_GAIN_DB;
    bool usable[kBands];
    for (uint32_t i = 0; i < kBands; ++i) usable[i] = kCentres[i] <= sample_rate * N60_MEASURE_UNMASK_HIGHEST_SECTION_FRACTION;
    double points[kPoints], targets[kPoints], weights[kPoints];
    uint32_t p = 0;
    for (uint32_t i = 0; i < kBands; ++i) {
        points[p] = kCentres[i];
        targets[p] = -cuts[i];
        weights[p] = 1;
        ++p;
        if (i + 1 < kBands) {
            points[p] = std::sqrt(kCentres[i] * kCentres[i + 1]);
            targets[p] = -(cuts[i] + cuts[i + 1]) / 2;
            weights[p] = 0.35;
            ++p;
        }
    }
    double gains[kBands] = {};
    for (uint32_t i = 0; i < kBands; ++i) {
        if (usable[i]) gains[i] = std::max(minGain, std::min(0.0, -cuts[i]));
    }
    uint32_t columns[kBands];
    uint32_t m = 0;
    for (uint32_t i = 0; i < kBands; ++i) {
        if (usable[i]) columns[m++] = i;
    }
    if (m == 0) {
        std::copy(gains, gains + kBands, gains_db_out17);
        return N60_MEASURE_OK;
    }
    double jacobian[kPoints][kBands];
    double error[kPoints];
    double a[kBands][kBands + 1];
    double delta[kBands];
    for (uint32_t iteration = 0; iteration < N60_MEASURE_UNMASK_FIT_ITERATIONS; ++iteration) {
        for (uint32_t q = 0; q < kPoints; ++q) error[q] = targets[q] - responseDB(gains, points[q], sample_rate);
        // dB response per dB of section gain, at the unit cut (the response is close to linear in dB).
        for (uint32_t c = 0; c < m; ++c) {
            for (uint32_t q = 0; q < kPoints; ++q) {
                jacobian[q][c] = peakingDB(kCentres[columns[c]], -1, points[q], sample_rate) / -1;
            }
        }
        // Normal equations with a small ridge so isolated sections stay well conditioned.
        for (uint32_t r = 0; r < m; ++r) {
            for (uint32_t c = 0; c < m; ++c) {
                double s = 0;
                for (uint32_t q = 0; q < kPoints; ++q) s += weights[q] * jacobian[q][r] * jacobian[q][c];
                a[r][c] = s + (r == c ? 1e-3 : 0);
            }
            double b = 0;
            for (uint32_t q = 0; q < kPoints; ++q) b += weights[q] * jacobian[q][r] * error[q];
            a[r][m] = b;
        }
        if (!solve(a, m, delta)) break;
        for (uint32_t c = 0; c < m; ++c) {
            const uint32_t j = columns[c];
            gains[j] = std::max(minGain, std::min(0.0, gains[j] + delta[c]));
        }
    }
    // The skirts add: scale the whole set down until no frequency is cut by more than the limit.
    double scale = 1;
    double scaled[kBands];
    for (int k = 0; k < 12; ++k) {
        for (uint32_t i = 0; i < kBands; ++i) scaled[i] = gains[i] * scale;
        const double worst = minimumResponse(scaled, sample_rate);
        if (worst >= -N60_MEASURE_UNMASK_MAX_REALISED_CUT_DB) break;
        scale *= (N60_MEASURE_UNMASK_MAX_REALISED_CUT_DB / -worst) * 0.98;
    }
    for (uint32_t i = 0; i < kBands; ++i) gains_db_out17[i] = gains[i] * scale;
    return N60_MEASURE_OK;
}

void n60_measure_log_spaced(double low_hz, double high_hz, uint32_t count, double *out) {
    if (out == nullptr) return;
    const double ratio = high_hz / low_hz;
    for (uint32_t i = 0; i < count; ++i) {
        const double fraction = count == 1 ? 0 : static_cast<double>(i) / static_cast<double>(count - 1);
        out[i] = low_hz * std::pow(ratio, fraction);
    }
}

double n60_measure_band_energy_fraction(const double *centre_hz, const double *level_db, uint64_t count, double low_hz,
                                        double high_hz, double denominator_low_hz, double denominator_high_hz) {
    if (centre_hz == nullptr || level_db == nullptr) return 0;
    double numerator = 0, denominator = 0;
    for (uint64_t b = 0; b < count; ++b) {
        const double f = centre_hz[b];
        if (!std::isfinite(f) || !std::isfinite(level_db[b])) continue;
        const double power = std::pow(10.0, level_db[b] / 10);
        if (!std::isfinite(power)) continue;
        if (f >= denominator_low_hz && f <= denominator_high_hz) denominator += power;
        if (f >= low_hz && f <= high_hz) numerator += power;
    }
    if (!(denominator > 1e-30)) return 0;
    return std::min(std::max(numerator / denominator, 0.0), 1.0);
}

double n60_measure_ambient_smooth(double current, double target, double elapsed_seconds, double rise_seconds,
                                  double fall_seconds) {
    if (!(elapsed_seconds > 0)) return current;
    const bool increasing = std::fabs(target) > std::fabs(current) + 0.000001;
    const double tau = increasing ? rise_seconds : fall_seconds;
    const double alpha = 1 - std::exp(-elapsed_seconds / std::max(tau, 0.001));
    return current + (target - current) * alpha;
}

}  // extern "C"

// ---- Guided quiet baseline (measure ABI v22, E30 S1). Rules and order in n60/measure.h. ----

namespace {

double baseline_floor(double level) { return std::max(level, static_cast<double>(N60_MEASURE_BASELINE_FLOOR_DBFS)); }

// Population mean and standard deviation of a strided column, two passes in index order.
void baseline_column_stats(const double *values, uint64_t count, uint64_t stride, double *mean, double *deviation,
                           double *power_mean, double *range) {
    double sum = 0, power = 0, low = 0, high = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double v = baseline_floor(values[i * stride]);
        sum += v;
        power += std::pow(10.0, v / 10);
        if (i == 0 || v < low) low = v;
        if (i == 0 || v > high) high = v;
    }
    const double m = sum / static_cast<double>(count);
    double squares = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double d = baseline_floor(values[i * stride]) - m;
        squares += d * d;
    }
    if (mean != nullptr) *mean = m;
    if (deviation != nullptr) *deviation = std::sqrt(squares / static_cast<double>(count));
    if (power_mean != nullptr) *power_mean = 10 * std::log10(power / static_cast<double>(count));
    if (range != nullptr) *range = high - low;
}

}  // namespace

extern "C" {

int32_t n60_measure_baseline_steadiness(const double *level_dbfs, const double *playback_peak_dbfs, uint64_t windows,
                                        double window_seconds, const double *band_dbfs, uint64_t bands,
                                        double *out_level_dbfs, double *out_band_dbfs, double *out_stats) {
    if (level_dbfs == nullptr || playback_peak_dbfs == nullptr || windows == 0 || (bands > 0 && band_dbfs == nullptr) ||
        !std::isfinite(window_seconds) || !(window_seconds > 0)) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    if (bands > N60_MEASURE_BASELINE_MAX_BANDS) return N60_MEASURE_ERR_SIZE;
    for (uint64_t w = 0; w < windows; ++w) {
        if (std::isnan(level_dbfs[w]) || level_dbfs[w] == HUGE_VAL) return N60_MEASURE_ERR_ARGUMENT;
        for (uint64_t b = 0; b < bands; ++b) {
            const double v = band_dbfs[w * bands + b];
            if (std::isnan(v) || v == HUGE_VAL) return N60_MEASURE_ERR_ARGUMENT;
        }
    }

    double level_power = 0, level_deviation = 0, level_range = 0;
    baseline_column_stats(level_dbfs, windows, 1, nullptr, &level_deviation, &level_power, &level_range);
    double deviations[N60_MEASURE_BASELINE_MAX_BANDS];
    for (uint64_t b = 0; b < bands; ++b) {
        double band_power = 0;
        baseline_column_stats(band_dbfs + b, windows, bands, nullptr, &deviations[b], &band_power, nullptr);
        if (out_band_dbfs != nullptr) out_band_dbfs[b] = band_power;
    }
    double median_band_deviation = 0;
    if (bands > 0) {
        std::sort(deviations, deviations + bands);
        median_band_deviation =
            (bands % 2 == 1) ? deviations[bands / 2] : 0.5 * (deviations[bands / 2 - 1] + deviations[bands / 2]);
    }
    if (out_level_dbfs != nullptr) *out_level_dbfs = level_power;
    if (out_stats != nullptr) {
        out_stats[0] = level_range;
        out_stats[1] = level_deviation;
        out_stats[2] = median_band_deviation;
    }

    for (uint64_t w = 0; w < windows; ++w) {
        const double peak = playback_peak_dbfs[w];
        if (std::isnan(peak) || peak > N60_MEASURE_BASELINE_MAX_PLAYBACK_DBFS) return N60_MEASURE_BASELINE_PLAYING;
    }
    if (static_cast<double>(windows) * window_seconds < N60_MEASURE_BASELINE_REQUIRED_SECONDS - 0.001) {
        return N60_MEASURE_BASELINE_TOO_SHORT;
    }
    if (level_range > N60_MEASURE_BASELINE_MAX_LEVEL_RANGE_DB || level_deviation > N60_MEASURE_BASELINE_MAX_LEVEL_SPREAD_DB) {
        return N60_MEASURE_BASELINE_LEVEL_UNSTEADY;
    }
    if (median_band_deviation > N60_MEASURE_BASELINE_MAX_BAND_SPREAD_DB) return N60_MEASURE_BASELINE_SPECTRUM_UNSTEADY;
    return N60_MEASURE_BASELINE_STEADY;
}

}  // extern "C"
