// E14 S1, method revised in S1b: stereo upmix engine. Design note: docs/epics/E14.md (S1b design note).
//
// Per STFT bin up to 20 kHz the engine keeps recursive (0.25 s) estimates of P_LL = E|X_L|^2, P_RR = E|X_R|^2 and
// Q = Re E[X_L X_R*]. The inter-channel correlation coefficient r = Q / sqrt(P_LL P_RR) gives a real primary mask
// m = smoothstep(r; 0.5, 0.9), the same for both channels (a one-sided bin takes m = 1, tapered over -65..-55 dB, E14 G6).
// The primary is P = m X and the ambience the plain residual A = X - P, per channel. The pan index is level only, theta = atan2(sqrt(P_RR), sqrt(P_LL));
// the phase of the cross-spectrum is never read. The primary is re-panned over L, C, R with pairwise constant-power gains
// through real per-bin gains (L' scales P_L, R' scales P_R, only C' is a sum); the ambience goes to the surrounds and
// heights through per-speaker seeded decorrelators.
//
// Sources (independently written from the public descriptions; docs/PROVENANCE.md, E14 S1b): the inter-channel
// correlation mask and frequency-domain upmix of Avendano and Jot, ICASSP 2002 and JAES 52(7/8), 2004, and the expired
// US 7,567,845, US 7,412,380, US 7,257,231 and US 8,280,077; pairwise constant-power panning, Pulkki, JAES 45(6), 1997;
// all-pass decorrelation, Kendall, Computer Music Journal 19(4), 1995. E14 S4 (G1) checked the ICASSP 2002, CMJ 1995 and patent
// records; the two AES journal records are not yet checked (docs/epics/E14.md, G1).
#include "upmix.hpp"

#include <cmath>
#include <cstring>
#include <new>

#include "../fft.hpp"
#include "n60/nothrow_array.hpp"

namespace n60::upmix {

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kSmoothSeconds = 0.25;   // statistics time constant
constexpr double kRampSeconds = 0.05;     // strength ramp time constant
constexpr double kWarmSeconds = 0.3;      // strength fades in over this much programme after a reset
constexpr float kCorrLow = 0.5f;          // correlation coefficient at or below this: the bin is all ambience
constexpr float kCorrHigh = 0.9f;         // correlation coefficient at or above this: the bin is all primary
constexpr float kOneSidedLo = 3.16227766e-7f;  // weaker channel power below -65 dB of the stronger: the bin is all primary
constexpr float kOneSidedHi = 3.16227766e-6f;  // above -55 dB the correlation mask applies in full; between, a taper (G6)
constexpr float kMaxGain = 2.0f;          // bound on each real re-panning gain
constexpr float kSilenceFrame = 1e-10f;   // mean frame power (about -100 dBFS) below which warm-up does not advance

// num / den clamped to kMaxGain, and 0 where den is below 1e-6 (the lane carries none of that channel).
float gainOver(float num, float den) {
    if (den < 1e-6f) return 0.0f;
    const float q = num / den;
    return q > kMaxGain ? kMaxGain : (q < -kMaxGain ? -kMaxGain : q);
}

uint32_t roundUp4(uint32_t v) { return (v + 3u) & ~3u; }

uint32_t xorshift(uint32_t &s) {
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    return s;
}

bool isLeftAmbient(uint32_t r) {
    return r == N60_ROLE_SIDE_LEFT || r == N60_ROLE_REAR_LEFT || r == N60_ROLE_WIDE_LEFT ||
           r == N60_ROLE_TOP_FRONT_LEFT || r == N60_ROLE_TOP_MIDDLE_LEFT || r == N60_ROLE_TOP_REAR_LEFT;
}
bool isRightAmbient(uint32_t r) {
    return r == N60_ROLE_SIDE_RIGHT || r == N60_ROLE_REAR_RIGHT || r == N60_ROLE_WIDE_RIGHT ||
           r == N60_ROLE_TOP_FRONT_RIGHT || r == N60_ROLE_TOP_MIDDLE_RIGHT || r == N60_ROLE_TOP_REAR_RIGHT;
}

}  // namespace

uint32_t Engine::frameLengthFor(double sampleRate) N60_RT_NONBLOCKING {
    if (!(sampleRate >= 8000.0 && sampleRate <= 768000.0)) return 0;
    // 1024 * 2^round(log2(rate / 48 kHz)), clamped to 128..16384: the octave whose geometric centre band holds the rate.
    // Plain arithmetic (no libm) so the latency query is realtime-safe.
    const double ratio = sampleRate / 48000.0;
    uint32_t n = 128;
    double edge = 0.125 * 1.4142135623730951;  // upper edge of the 128 band
    while (n < 16384 && ratio >= edge) {
        n <<= 1;
        edge *= 2.0;
    }
    return n;
}

uint32_t Engine::settleFramesFor(double sampleRate) N60_RT_NONBLOCKING {
    const uint32_t n = frameLengthFor(sampleRate);
    if (n == 0) return 0;
    const uint32_t hop = n / 4;
    const double hops = kWarmSeconds * sampleRate / hop;
    uint32_t whole = static_cast<uint32_t>(hops);
    if (static_cast<double>(whole) < hops) ++whole;  // ceil
    return n + whole * hop;
}

uint32_t Engine::quietTailFrames() const {
    if (n_ == 0) return 0;
    // The STFT: the input frame flushes in n, the overlap-add in another n, plus the hop queued ahead.
    uint64_t frames = 2ull * n_ + hop_;
    // The decorrelators: after their input is zero, each lattice section's ring decays by |g| per pass of its delay until
    // flush-to-zero clears it. kDecorDecayLn bounds ln(peak / FLT_MIN) for any input the engine accepts (|x| < 1e6, per-bin
    // gains below 3, a 16384-point overlap-add of four frames, all-pass build-up below 4 per section: under 2^48 / 2^-126),
    // and the factor 2 covers the cascade's t^k |g|^t shape. The slowest ambient lane bounds the stage.
    constexpr double kDecorDecayLn = 174.0 * 0.6931471805599453;
    uint64_t worst = 0;
    for (uint32_t i = 0; i < leftCount_ + rightCount_; ++i) {
        const Decor &d = i < leftCount_ ? left_[i] : right_[i - leftCount_];
        uint64_t lane = 0;
        for (uint32_t s = 0; s < kDecorStages; ++s) {
            double g = d.g[s] < 0.0f ? -static_cast<double>(d.g[s]) : static_cast<double>(d.g[s]);
            // planDecorrelators builds |g| in [0.45, 0.6]; the clamp keeps the bound finite if that ever changes.
            g = g < 1e-6 ? 1e-6 : (g > 0.99 ? 0.99 : g);
            const double passes = kDecorDecayLn / -std::log(g) + 1.0;
            lane += static_cast<uint64_t>(passes) * d.delay[s] + d.delay[s];
        }
        worst = lane > worst ? lane : worst;
    }
    frames += 2ull * worst;
    return frames > 0xffffffffull ? 0xffffffffu : static_cast<uint32_t>(frames);
}

uint32_t Engine::planDecorrelators(const n60_upmix_config &cfg, Decor *left, uint32_t &leftCount, Decor *right,
                                   uint32_t &rightCount, int32_t &laneFl, int32_t &laneFr, int32_t &laneC, bool &ok) {
    ok = false;
    laneFl = laneFr = laneC = -1;
    leftCount = rightCount = 0;
    if (cfg.structSize != sizeof(n60_upmix_config) || cfg.channelCount < 2 || cfg.channelCount > N60_LAYOUT_MAX_CHANNELS) return 0;
    if (frameLengthFor(cfg.sampleRate) == 0) return 0;
    uint64_t seen = 0;
    for (uint32_t c = 0; c < cfg.channelCount; ++c) {
        const uint32_t r = cfg.roles[c];
        if (r == N60_ROLE_UNUSED) continue;
        if (r >= 64u || (seen & (uint64_t{1} << r))) return 0;  // out of range or a duplicate role
        seen |= uint64_t{1} << r;
        if (r == N60_ROLE_FRONT_LEFT) laneFl = static_cast<int32_t>(c);
        else if (r == N60_ROLE_FRONT_RIGHT) laneFr = static_cast<int32_t>(c);
        else if (r == N60_ROLE_FRONT_CENTER) laneC = static_cast<int32_t>(c);
        else if (isLeftAmbient(r)) {
            if (leftCount >= kMaxAmbientPerSide) return 0;
            left[leftCount++].lane = c;
        } else if (isRightAmbient(r)) {
            if (rightCount >= kMaxAmbientPerSide) return 0;
            right[rightCount++].lane = c;
        }
    }
    if (laneFl < 0 || laneFr < 0) return 0;

    // Decorrelator delays and gains (seeded), in lane order per side.
    static const double kLo[kDecorStages] = {1.3, 3.1, 5.3, 8.2};
    static const double kHi[kDecorStages] = {3.0, 5.2, 8.0, 12.0};
    uint32_t decorFloats = 0;
    auto planDecor = [&](Decor &d, uint32_t role) {
        uint32_t s = (cfg.seed * 2654435761u) ^ ((role + 1u) * 0x9E3779B1u);
        if (s == 0) s = 0x1234567u;
        for (uint32_t i = 0; i < kDecorStages; ++i) {
            const double u1 = (xorshift(s) >> 8) / 16777216.0;
            const double u2 = (xorshift(s) >> 8) / 16777216.0;
            const double ms = kLo[i] + (kHi[i] - kLo[i]) * u1;
            uint32_t dl = static_cast<uint32_t>(std::lround(cfg.sampleRate * ms / 1000.0));
            d.delay[i] = dl < 2 ? 2 : dl;
            d.pos[i] = 0;
            d.buf[i] = nullptr;
            d.g[i] = static_cast<float>((i & 1u ? -1.0 : 1.0) * (0.45 + 0.15 * u2));
            decorFloats += roundUp4(d.delay[i]);
        }
    };
    uint32_t li = 0, ri = 0;
    for (uint32_t c = 0; c < cfg.channelCount; ++c) {
        if (isLeftAmbient(cfg.roles[c])) planDecor(left[li++], cfg.roles[c]);
        else if (isRightAmbient(cfg.roles[c])) planDecor(right[ri++], cfg.roles[c]);
    }
    ok = true;
    return decorFloats;
}

namespace {
uint32_t coreFloats(uint32_t n) {
    const uint32_t bins = n / 2 + 1;
    const uint32_t planFloats = roundUp4(static_cast<uint32_t>((fft::realPlanBytes(n) + 3) / 4));
    return planFloats + 2 * roundUp4(n) + 2 * roundUp4(n) /* windows, rings */ + 2 * roundUp4(n + 2) + 5 * roundUp4(n + 2) +
           5 * roundUp4(n) + 5 * roundUp4(n) + 3 * roundUp4(bins) + 64;
}
}  // namespace

size_t Engine::arenaFloats(const n60_upmix_config &cfg) {
    Decor l[kMaxAmbientPerSide], r[kMaxAmbientPerSide];
    uint32_t lc = 0, rc = 0;
    int32_t fl = -1, fr = -1, c = -1;
    bool ok = false;
    const uint32_t decor = planDecorrelators(cfg, l, lc, r, rc, fl, fr, c, ok);
    if (!ok) return 0;
    return static_cast<size_t>(coreFloats(frameLengthFor(cfg.sampleRate))) + decor;
}

bool Engine::init(const n60_upmix_config &cfg, float *arena, size_t floats) {
    n_ = 0;
    bool ok = false;
    const uint32_t decorFloats = planDecorrelators(cfg, left_, leftCount_, right_, rightCount_, laneFl_, laneFr_, laneC_, ok);
    if (!ok || arena == nullptr) return false;
    const uint32_t n = frameLengthFor(cfg.sampleRate);
    const uint32_t bins = n / 2 + 1;
    const uint32_t planFloats = roundUp4(static_cast<uint32_t>((fft::realPlanBytes(n) + 3) / 4));
    if (floats < static_cast<size_t>(coreFloats(n)) + decorFloats) return false;
    uint32_t off = 0;
    auto take = [&](uint32_t count) {
        float *p = arena + off;
        off += roundUp4(count);
        return p;
    };
    plan_ = take(planFloats);
    if (!fft::realPlanInit(plan_, n)) return false;
    inL_ = take(n);
    inR_ = take(n);
    wnd_ = take(n);
    synth_ = take(n);
    specL_ = take(n + 2);
    specR_ = take(n + 2);
    for (int j = 0; j < 5; ++j) out_[j] = take(n + 2);
    for (int j = 0; j < 5; ++j) ola_[j] = take(n);
    for (int j = 0; j < 5; ++j) fifo_[j] = take(n);
    pll_ = take(bins);
    prr_ = take(bins);
    plr_ = take(bins);
    for (uint32_t i = 0; i < leftCount_; ++i)
        for (uint32_t s = 0; s < kDecorStages; ++s) left_[i].buf[s] = take(left_[i].delay[s]);
    for (uint32_t i = 0; i < rightCount_; ++i)
        for (uint32_t s = 0; s < kDecorStages; ++s) right_[i].buf[s] = take(right_[i].delay[s]);

    n_ = n;
    hop_ = n / 4;
    bins_ = bins;
    channels_ = cfg.channelCount;
    fs_ = cfg.sampleRate;
    const double kmax = std::floor(N60_UPMIX_MAX_HZ / (fs_ / n));
    kMax_ = kmax > bins - 1 ? bins - 1 : static_cast<uint32_t>(kmax);
    smoothA_ = static_cast<float>(std::exp(-static_cast<double>(hop_) / (fs_ * kSmoothSeconds)));
    strengthA_ = static_cast<float>(1.0 - std::exp(-static_cast<double>(hop_) / (fs_ * kRampSeconds)));
    warmNeeded_ = static_cast<uint32_t>(std::ceil(kWarmSeconds * fs_ / hop_));
    leftGain_ = leftCount_ ? static_cast<float>(1.0 / std::sqrt(static_cast<double>(leftCount_))) : 0.0f;
    rightGain_ = rightCount_ ? static_cast<float>(1.0 / std::sqrt(static_cast<double>(rightCount_))) : 0.0f;
    // sqrt(Hann) analysis and synthesis; periodic Hann at hop n/4 sums to 2, folded into the synthesis window.
    for (uint32_t i = 0; i < n; ++i) {
        const double h = 0.5 * (1.0 - std::cos(2.0 * kPi * i / n));
        wnd_[i] = static_cast<float>(std::sqrt(h));
        synth_[i] = static_cast<float>(0.5 * std::sqrt(h));
    }
    float s = cfg.strength;
    target_ = (s >= 0.0f && s <= 1.0f) ? s : (s > 1.0f ? 1.0f : 0.0f);
    reset();
    return true;
}

void Engine::reset() N60_RT_NONBLOCKING {
    if (n_ == 0) return;
    // Everything the engine owns past the plan and the windows restarts from silence.
    const uint32_t clear = n_;
    for (uint32_t i = 0; i < clear; ++i) {
        inL_[i] = inR_[i] = 0.0f;
        for (int j = 0; j < 5; ++j) {
            ola_[j][i] = 0.0f;
            fifo_[j][i] = 0.0f;
        }
    }
    for (uint32_t k = 0; k < bins_; ++k) pll_[k] = prr_[k] = plr_[k] = 0.0f;
    auto clearDecor = [](Decor &d) {
        for (uint32_t s = 0; s < kDecorStages; ++s) {
            d.pos[s] = 0;
            for (uint32_t i = 0; i < d.delay[s]; ++i) d.buf[s][i] = 0.0f;
        }
    };
    for (uint32_t i = 0; i < leftCount_; ++i) clearDecor(left_[i]);
    for (uint32_t i = 0; i < rightCount_; ++i) clearDecor(right_[i]);
    hopCount_ = 0;
    inPos_ = 0;
    fifoR_ = 0;
    fifoW_ = hop_;  // primed with one hop of zeros: total latency is exactly one frame
    warmFrames_ = 0;
    current_ = target_;
}

void Engine::setStrength(float strength) N60_RT_NONBLOCKING {
    target_ = (strength >= 0.0f && strength <= 1.0f) ? strength : (strength > 1.0f ? 1.0f : 0.0f);
}

void Engine::decorrelateBlock(Decor &d, float *buf, uint32_t n) N60_RT_NONBLOCKING {
    // Schroeder all-pass cascade, lattice form: w = x + g w[n-d]; y = -g w + w[n-d]. Unit magnitude at every frequency.
    // One section runs over the whole run before the next: each section's sample i depends only on the previous section's
    // sample i and its own ring, so the result is bit-identical to running the cascade sample by sample (E14 S2, G5).
    for (uint32_t s = 0; s < kDecorStages; ++s) {
        float *b = d.buf[s];
        const float g = d.g[s];
        const uint32_t len = d.delay[s];
        uint32_t pos = d.pos[s];
        for (uint32_t i = 0; i < n; ++i) {
            const float wd = b[pos];
            const float w = buf[i] + g * wd;
            buf[i] = wd - g * w;
            b[pos] = w;
            if (++pos == len) pos = 0;
        }
        d.pos[s] = pos;
    }
}

void Engine::process(const float *left, const float *right, float *const *out, uint32_t frames) N60_RT_NONBLOCKING {
    if (n_ == 0) return;
    const uint32_t mask = n_ - 1;
    uint32_t done = 0;
    while (done < frames) {
        uint32_t chunk = frames - done;
        if (chunk > hop_ - hopCount_) chunk = hop_ - hopCount_;
        for (uint32_t i = 0; i < chunk; ++i) {
            const float l = left[done + i], r = right[done + i];
            inL_[inPos_] = (l > -1e6f && l < 1e6f) ? l : 0.0f;
            inR_[inPos_] = (r > -1e6f && r < 1e6f) ? r : 0.0f;
            inPos_ = (inPos_ + 1) & mask;
        }
        hopCount_ += chunk;
        if (hopCount_ == hop_) {
            hopCount_ = 0;
            runFrame();
        }
        for (uint32_t c = 0; c < channels_; ++c)
            for (uint32_t i = 0; i < chunk; ++i) out[c][done + i] = 0.0f;
        const uint32_t start = fifoR_;
        for (uint32_t i = 0; i < chunk; ++i) {
            const uint32_t at = (start + i) & mask;
            out[laneFl_][done + i] = fifo_[0][at];
            out[laneFr_][done + i] = fifo_[2][at];
            if (laneC_ >= 0) out[laneC_][done + i] = fifo_[1][at];
        }
        // Ambient speakers: the side's ambience into the lane, the speaker's all-pass cascade in place, then the share gain.
        for (uint32_t s = 0; s < leftCount_ + rightCount_; ++s) {
            const bool isLeft = s < leftCount_;
            Decor &d = isLeft ? left_[s] : right_[s - leftCount_];
            const float *src = fifo_[isLeft ? 3 : 4];
            const float gain = isLeft ? leftGain_ : rightGain_;
            float *dst = out[d.lane] + done;
            for (uint32_t i = 0; i < chunk; ++i) dst[i] = src[(start + i) & mask];
            decorrelateBlock(d, dst, chunk);
            for (uint32_t i = 0; i < chunk; ++i) dst[i] = gain * dst[i];
        }
        fifoR_ = start + chunk;
        done += chunk;
    }
}

void Engine::runFrame() N60_RT_NONBLOCKING {
    const uint32_t n = n_, mask = n_ - 1;
    float energy = 0.0f;
    bool quiet = true;
    for (uint32_t i = 0; i < n; ++i) {
        const uint32_t at = (inPos_ + i) & mask;
        const float l = inL_[at], r = inR_[at];
        energy += l * l + r * r;
        quiet = quiet && l == 0.0f && r == 0.0f;
        specL_[i] = l * wnd_[i];
        specR_[i] = r * wnd_[i];
    }

    current_ += (target_ - current_) * strengthA_;
    if (std::fabs(target_ - current_) < 1e-5f) current_ = target_;
    if (energy / static_cast<float>(n) > kSilenceFrame && warmFrames_ < warmNeeded_) ++warmFrames_;
    const float warm = static_cast<float>(warmFrames_) / static_cast<float>(warmNeeded_);
    const float s = current_ * warm;
    effective_ = s;
    const float a = smoothA_, b = 1.0f - smoothA_;

    if (quiet) {
        // E14 S4 (G8): an all-zero frame has an all-zero spectrum, so every per-bin output is zero and each statistic only
        // decays (a P + b 0 = a P). The same values as the full path below, without the transforms or the bin loop: the
        // idle render keeps this stage running on its zero lanes (idle class Keep), and this is what it then costs.
        for (uint32_t k = 0; k <= kMax_; ++k) {
            pll_[k] = a * pll_[k];
            prr_[k] = a * prr_[k];
            plr_[k] = a * plr_[k];
        }
        for (int j = 0; j < 5; ++j) {
            float *ola = ola_[j];
            for (uint32_t i = 0; i < hop_; ++i) fifo_[j][(fifoW_ + i) & mask] = ola[i];
            for (uint32_t i = 0; i + hop_ < n; ++i) ola[i] = ola[i + hop_];
            for (uint32_t i = n - hop_; i < n; ++i) ola[i] = 0.0f;
        }
        fifoW_ += hop_;
        return;
    }
    fft::forwardReal(plan_, specL_);
    fft::forwardReal(plan_, specR_);

    const float kA = static_cast<float>(N60_UPMIX_AMBIENCE_FRACTION);
    const float movedL = leftCount_ ? s * kA : 0.0f;
    const float movedR = rightCount_ ? s * kA : 0.0f;
    const float keepL = std::sqrt(1.0f - movedL), keepR = std::sqrt(1.0f - movedR);
    const float moveGainL = std::sqrt(movedL), moveGainR = std::sqrt(movedR);
    const bool hasC = laneC_ >= 0;
    const float quarterPi = static_cast<float>(kPi / 4.0), halfPi = static_cast<float>(kPi / 2.0);

    for (uint32_t k = 0; k < bins_; ++k) {
        const float xlr = specL_[2 * k], xli = specL_[2 * k + 1];
        const float xrr = specR_[2 * k], xri = specR_[2 * k + 1];
        float oL[2] = {xlr, xli}, oC[2] = {0, 0}, oR[2] = {xrr, xri}, mL[2] = {0, 0}, mR[2] = {0, 0};
        if (k <= kMax_) {
            pll_[k] = a * pll_[k] + b * (xlr * xlr + xli * xli);
            prr_[k] = a * prr_[k] + b * (xrr * xrr + xri * xri);
            plr_[k] = a * plr_[k] + b * (xlr * xrr + xli * xri);  // Re(L R*): the imaginary part is never kept
            const float pll = pll_[k], prr = prr_[k];
            const float tot = pll + prr;
            if (tot > 1e-20f) {
                // Primary mask: smoothstep of the inter-channel correlation coefficient, one real gain for both channels.
                // A one-sided bin is wholly primary, so a source on one channel stays on it.
                const float lo = pll < prr ? pll : prr, hi = pll < prr ? prr : pll;
                float m = 1.0f;
                const float den = std::sqrt(pll) * std::sqrt(prr);  // separate roots: no underflow of pll * prr
                if (lo >= kOneSidedLo * hi && den > 0.0f) {
                    float r = plr_[k] / den;
                    r = r < -1.0f ? -1.0f : (r > 1.0f ? 1.0f : r);
                    float t = (r - kCorrLow) / (kCorrHigh - kCorrLow);
                    t = t < 0.0f ? 0.0f : (t > 1.0f ? 1.0f : t);
                    m = t * t * (3.0f - 2.0f * t);
                    // E14 S2 (G6): between -65 and -55 dB of level difference the mask tapers to 1, linear in dB, so
                    // content near the one-sided limit does not flip between primary and ambience.
                    if (lo < kOneSidedHi * hi) {
                        const float u = 0.1f * (10.0f * std::log10(lo / hi) + 65.0f);  // 0 at -65 dB, 1 at -55 dB
                        const float w = u < 0.0f ? 0.0f : (u > 1.0f ? 1.0f : u);
                        m = 1.0f - w * (1.0f - m);
                    }
                }
                // Primary P = m X and ambience A = X - P, per channel.
                const float pLr = m * xlr, pLi = m * xli, pRr = m * xrr, pRi = m * xri;
                const float aLr = xlr - pLr, aLi = xli - pLi, aRr = xrr - pRr, aRi = xri - pRi;
                // Pan index from the channel levels only.
                const float cosT = std::sqrt(pll / tot), sinT = std::sqrt(prr / tot);
                const float theta = std::atan2(sinT, cosT);
                float g0[3] = {cosT, 0.0f, sinT}, g1[3] = {cosT, 0.0f, sinT};
                if (hasC) {
                    if (theta < quarterPi) {
                        const float a1 = theta / quarterPi * halfPi;
                        g1[0] = std::cos(a1); g1[1] = std::sin(a1); g1[2] = 0.0f;
                    } else {
                        const float a1 = (theta - quarterPi) / quarterPi * halfPi;
                        g1[0] = 0.0f; g1[1] = std::cos(a1); g1[2] = std::sin(a1);
                    }
                }
                float g[3];
                for (int j = 0; j < 3; ++j) g[j] = (1.0f - s) * g0[j] + s * g1[j];
                const float gn = std::sqrt(g[0] * g[0] + g[1] * g[1] + g[2] * g[2]);
                if (gn > 1e-12f) { g[0] /= gn; g[1] /= gn; g[2] /= gn; }
                // Real per-bin gains; L' and R' scale their own channel, only the centre is a sum.
                const float wL = gainOver(g[0], cosT), wR = gainOver(g[2], sinT), wC = gainOver(g[1], cosT + sinT);
                oL[0] = keepL * aLr + wL * pLr; oL[1] = keepL * aLi + wL * pLi;
                oC[0] = wC * (pLr + pRr); oC[1] = wC * (pLi + pRi);
                oR[0] = keepR * aRr + wR * pRr; oR[1] = keepR * aRi + wR * pRi;
                mL[0] = moveGainL * aLr; mL[1] = moveGainL * aLi;
                mR[0] = moveGainR * aRr; mR[1] = moveGainR * aRi;
                // Per-bin output power equals input power (clamped rescale).
                const float inP = xlr * xlr + xli * xli + xrr * xrr + xri * xri;
                const float outP = oL[0] * oL[0] + oL[1] * oL[1] + oC[0] * oC[0] + oC[1] * oC[1] + oR[0] * oR[0] +
                                   oR[1] * oR[1] + mL[0] * mL[0] + mL[1] * mL[1] + mR[0] * mR[0] + mR[1] * mR[1];
                if (outP > 1e-30f && inP > 1e-30f) {
                    float nrm = std::sqrt(inP / outP);
                    nrm = nrm < 0.7f ? 0.7f : (nrm > 1.5f ? 1.5f : nrm);
                    for (int j = 0; j < 2; ++j) { oL[j] *= nrm; oC[j] *= nrm; oR[j] *= nrm; mL[j] *= nrm; mR[j] *= nrm; }
                }
            }
        }
        out_[0][2 * k] = oL[0]; out_[0][2 * k + 1] = oL[1];
        out_[1][2 * k] = oC[0]; out_[1][2 * k + 1] = oC[1];
        out_[2][2 * k] = oR[0]; out_[2][2 * k + 1] = oR[1];
        out_[3][2 * k] = mL[0]; out_[3][2 * k + 1] = mL[1];
        out_[4][2 * k] = mR[0]; out_[4][2 * k + 1] = mR[1];
    }
    for (int j = 0; j < 5; ++j) {
        out_[j][1] = 0.0f;                  // DC and Nyquist are real
        out_[j][2 * (bins_ - 1) + 1] = 0.0f;
        fft::inverseReal(plan_, out_[j]);
        float *ola = ola_[j];
        for (uint32_t i = 0; i < n; ++i) ola[i] += out_[j][i] * synth_[i];
        // The first hop of the accumulator is final: queue it, then slide the accumulator down one hop.
        for (uint32_t i = 0; i < hop_; ++i) fifo_[j][(fifoW_ + i) & mask] = ola[i];
        for (uint32_t i = 0; i + hop_ < n; ++i) ola[i] = ola[i + hop_];
        for (uint32_t i = n - hop_; i < n; ++i) ola[i] = 0.0f;
    }
    fifoW_ += hop_;
}

}  // namespace n60::upmix

extern "C" {

uint32_t n60_upmix_abi_version(void) { return N60_UPMIX_ABI_VERSION; }

uint32_t n60_upmix_frame_length(double sampleRate) { return n60::upmix::Engine::frameLengthFor(sampleRate); }

uint32_t n60_upmix_latency_frames(double sampleRate) { return n60::upmix::Engine::frameLengthFor(sampleRate); }

int32_t n60_upmix_process_offline(const n60_upmix_config *config, const float *left, const float *right, uint32_t frames,
                                  float *const *out, uint32_t blockFrames) {
    if (config == nullptr || left == nullptr || right == nullptr || out == nullptr) return N60_UPMIX_ERR_ARGUMENT;
    if (!(config->strength >= 0.0f && config->strength <= 1.0f)) return N60_UPMIX_ERR_ARGUMENT;
    if (config->structSize != sizeof(n60_upmix_config) || config->channelCount < 2 ||
        config->channelCount > N60_LAYOUT_MAX_CHANNELS)
        return N60_UPMIX_ERR_ARGUMENT;
    for (uint32_t c = 0; c < config->channelCount; ++c)
        if (out[c] == nullptr) return N60_UPMIX_ERR_ARGUMENT;
    const size_t floats = n60::upmix::Engine::arenaFloats(*config);
    if (floats == 0) return N60_UPMIX_ERR_ARGUMENT;
    n60::upmix::Engine *engine = new (std::nothrow) n60::upmix::Engine();
    if (engine == nullptr) return N60_UPMIX_ERR_ARGUMENT;
    n60::NothrowArray<float> arena;
    if (!arena.allocate(floats) || !engine->init(*config, &arena[0], floats)) {
        delete engine;
        return N60_UPMIX_ERR_ARGUMENT;
    }
    const uint32_t block = blockFrames == 0 ? (frames == 0 ? 1u : frames) : blockFrames;
    float *lanes[N60_LAYOUT_MAX_CHANNELS];
    for (uint32_t pos = 0; pos < frames; pos += block) {
        const uint32_t n = frames - pos < block ? frames - pos : block;
        for (uint32_t c = 0; c < config->channelCount; ++c) lanes[c] = out[c] + pos;
        engine->process(left + pos, right + pos, lanes, n);
    }
    delete engine;
    return N60_UPMIX_OK;
}

}  // extern "C"
