// E35 S3 part 5 (G6) reference-lab probe: surround from two speakers. At the eight standard rates it builds the
// capture-side virtual-speaker renderer (n60/xtc_surround.h) for 7.1 from closed-form responses (the oracle in
// e35_xtc_surround_reference.py evaluates the same formula itself), reading the layout channels from a ten-channel
// interleaved capture through a scrambled map, and prints:
//   RATE fs latency gain
//   MIX frames          then frames lines of the ten capture channels followed by the two ear outputs
//   IMPULSE c frames    (for three layout channels) then frames lines of the two ear outputs for an impulse on c
//   TAIL c early tail pulse frames   (E35 S3, G18) a second renderer whose responses carry a late tail (4 ms early,
//                       20 ms tail, closed form `full`); frames lines of the two ear outputs for the band-limited
//                       pulse (closed form `pulse`, pulse taps long) on layout channel c
#include "n60/graph.h"
#include "n60/xtc_surround.h"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

static constexpr uint32_t kTaps = 48;
static constexpr uint32_t kCapture = 10;
static constexpr uint32_t kMix = 512;
static constexpr uint32_t kImpulse = 256;

// The closed-form response of layout channel c at ear e (mirrored in the Python oracle).
static double response(uint32_t c, uint32_t e, uint32_t t) {
    const uint32_t d = 2u + (3u * c + 5u * e) % 7u;
    if (t < d) return 0.0;
    const double a = 0.3 + 0.05 * double((c + 2u * e) % 5u);
    return a * std::pow(0.8, double(t - d)) * std::cos(0.7 * double(t) + 0.3 * double(c) + 1.1 * double(e));
}

static uint32_t sourceFor(uint32_t c) { return (3u * c) % kCapture; }

// G18: the full response (early then late tail) of channel c at ear e, sample t at rate fs (mirrored in the oracle).
static double full(uint32_t c, uint32_t e, uint32_t t, double fs) {
    const uint32_t d = 4u + (c + 3u * e) % 5u;
    if (t < d) return 0.0;
    const double x = double(t) / fs, pi2 = 2.0 * M_PI;
    const double shape = std::cos(pi2 * 500.0 * x + double(c) + double(e)) + 0.6 * std::cos(pi2 * 3000.0 * x + 2.0 * c)
                         + 0.3 * std::cos(pi2 * 9000.0 * x + double(e));
    return 0.3 * std::exp(-(double(t - d) / fs) / 0.006) * shape;
}

// G18: a Blackman-windowed sinc low-pass at 16 kHz, 2 * round(fs / 4000) + 1 taps, unity DC gain (mirrored).
static std::vector<double> pulse(double fs) {
    const int half = static_cast<int>(std::lround(fs / 4000.0)), n = 2 * half + 1;
    std::vector<double> p(static_cast<size_t>(n));
    double sum = 0.0;
    for (int i = 0; i < n; ++i) {
        const double k = double(i - half), wc = 2.0 * M_PI * 16000.0 / fs;
        const double sinc = k == 0.0 ? wc / M_PI : std::sin(wc * k) / (M_PI * k);
        const double w = 0.42 - 0.5 * std::cos(2.0 * M_PI * i / (n - 1)) + 0.08 * std::cos(4.0 * M_PI * i / (n - 1));
        p[static_cast<size_t>(i)] = sinc * w;
        sum += sinc * w;
    }
    for (double &v : p) v /= sum;
    return p;
}

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    n60_layout layout{};
    if (n60_layout_standard(N60_LAYOUT_7_1, &layout) != N60_STATUS_OK) return 1;
    const uint32_t channels = layout.channelCount;
    std::vector<float> early(static_cast<size_t>(channels) * 2u * kTaps);
    for (uint32_t c = 0; c < channels; ++c)
        for (uint32_t e = 0; e < 2u; ++e)
            for (uint32_t t = 0; t < kTaps; ++t) early[(c * 2u + e) * kTaps + t] = static_cast<float>(response(c, e, t));
    uint32_t map[N60_XTC_SURROUND_MAX_CHANNELS] = {};
    for (uint32_t c = 0; c < channels; ++c) map[c] = sourceFor(c);

    for (double fs : rates) {
        n60_binaural_profile p{};
        p.structSize = sizeof p;
        p.taps = kTaps;
        p.orientations = 1;
        p.equalEarChannel = -1;
        p.responses = early.data();
        n60_xtc_surround_options o{};
        o.struct_size = sizeof o;
        o.max_block_frames = 256;
        o.sample_rate = fs;
        o.layout = &layout;
        o.profile = &p;
        o.source_channel = map;
        o.input_channel_count = kCapture;
        o.peak_safe = 0;

        auto render = [&](const std::vector<float> &capture, uint32_t frames, std::vector<float> &out) -> bool {
            n60_xtc_surround *r = nullptr;
            if (n60_xtc_surround_create(&o, &r) != N60_STATUS_OK) return false;
            const float *ptr[kCapture];
            uint32_t strides[kCapture];
            for (uint32_t i = 0; i < kCapture; ++i) {
                ptr[i] = capture.data() + i;
                strides[i] = kCapture;
            }
            out.assign(2u * frames, 0.0f);
            // Uneven calls, as a capture callback would make them.
            uint32_t done = 0, step = 37;
            while (done < frames) {
                const uint32_t n = frames - done < step ? frames - done : step;
                const float *at[kCapture];
                for (uint32_t i = 0; i < kCapture; ++i) at[i] = ptr[i] + static_cast<size_t>(done) * kCapture;
                n60_xtc_surround_process(r, at, strides, n, out.data() + 2u * done);
                done += n;
                step = step * 3u % 401u + 1u;
            }
            n60_xtc_surround_free(r);
            return true;
        };

        n60_xtc_surround *probe = nullptr;
        if (n60_xtc_surround_create(&o, &probe) != N60_STATUS_OK) return 2;
        std::printf("RATE %.0f %u %.9g\n", fs, n60_xtc_surround_latency_frames(probe), n60_xtc_surround_gain(probe));
        n60_xtc_surround_free(probe);

        std::vector<float> capture(static_cast<size_t>(kMix) * kCapture);
        uint32_t seed = 12345u;
        for (float &v : capture) {
            seed = 1664525u * seed + 1013904223u;
            v = static_cast<float>((double(seed >> 8) / 16777216.0 * 2.0 - 1.0) * 0.25);
        }
        std::vector<float> out;
        if (!render(capture, kMix, out)) return 3;
        std::printf("MIX %u\n", kMix);
        for (uint32_t n = 0; n < kMix; ++n) {
            for (uint32_t i = 0; i < kCapture; ++i) std::printf("%.9g ", capture[n * kCapture + i]);
            std::printf("%.9g %.9g\n", out[2u * n], out[2u * n + 1u]);
        }

        for (uint32_t c : {0u, 2u, 6u}) {
            std::vector<float> impulse(static_cast<size_t>(kImpulse) * kCapture, 0.0f);
            impulse[sourceFor(c)] = 1.0f;
            if (!render(impulse, kImpulse, out)) return 4;
            std::printf("IMPULSE %u %u\n", c, kImpulse);
            for (uint32_t n = 0; n < kImpulse; ++n) std::printf("%.9g %.9g\n", out[2u * n], out[2u * n + 1u]);
        }

        // G18: the late tail. The decimated tail path (internal rate at most 96 kHz) is band-limited, so the input is.
        const uint32_t earlyTaps = static_cast<uint32_t>(std::lround(0.004 * fs));
        const uint32_t tailTaps = static_cast<uint32_t>(std::lround(0.02 * fs));
        std::vector<float> tEarly(static_cast<size_t>(channels) * 2u * earlyTaps), tTail(static_cast<size_t>(channels) * 2u * tailTaps);
        for (uint32_t c = 0; c < channels; ++c) {
            for (uint32_t e = 0; e < 2u; ++e) {
                for (uint32_t t = 0; t < earlyTaps; ++t) tEarly[(c * 2u + e) * earlyTaps + t] = static_cast<float>(full(c, e, t, fs));
                for (uint32_t t = 0; t < tailTaps; ++t) {
                    tTail[(c * 2u + e) * tailTaps + t] = static_cast<float>(full(c, e, earlyTaps + t, fs));
                }
            }
        }
        p.taps = earlyTaps;
        p.responses = tEarly.data();
        p.tailTaps = tailTaps;
        p.tailResponses = tTail.data();
        const std::vector<double> pl = pulse(fs);
        const uint32_t tc = 2u;
        const uint32_t frames = 128u + static_cast<uint32_t>(pl.size()) + earlyTaps + tailTaps + 64u;
        std::vector<float> excite(static_cast<size_t>(frames) * kCapture, 0.0f);
        for (size_t i = 0; i < pl.size(); ++i) excite[i * kCapture + sourceFor(tc)] = static_cast<float>(pl[i]);
        if (!render(excite, frames, out)) return 5;
        std::printf("TAIL %u %u %u %zu %u\n", tc, earlyTaps, tailTaps, pl.size(), frames);
        for (uint32_t n = 0; n < frames; ++n) std::printf("%.9g %.9g\n", out[2u * n], out[2u * n + 1u]);
        p.taps = kTaps;
        p.responses = early.data();
        p.tailTaps = 0;
        p.tailResponses = nullptr;
    }
    return 0;
}
